// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {stdJson} from "forge-std/StdJson.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {VeilVaultHook} from "../src/VeilVaultHook.sol";
import {VeilVaultBacktest} from "../src/VeilVaultBacktest.sol";

/// @notice (Re)deploys only VeilVaultBacktest next to an existing deployment (deployments/<chainId>.json)
///         and registers that deployment's reference pool (fee 500, tick spacing 10, no hook).
///
/// Env: BACKTEST_STEP (default 100), BREVIS_REQUEST (default none).
contract DeployBacktest is Script {
    using stdJson for string;

    function run() external {
        string memory path = string.concat("deployments/", vm.toString(block.chainid), ".json");
        string memory dep = vm.readFile(path);
        uint32 step = uint32(vm.envOr("BACKTEST_STEP", uint256(100)));
        address brevisRequest = vm.envOr("BREVIS_REQUEST", address(0));
        bytes32 vkHash = vm.readFile("circuit/artifacts/backtest_circuit.json").readBytes32(".appVkHash");

        PoolKey memory refKey = PoolKey(
            Currency.wrap(dep.readAddress(".token0")),
            Currency.wrap(dep.readAddress(".token1")),
            500,
            10,
            IHooks(address(0))
        );

        vm.startBroadcast();
        VeilVaultBacktest backtest = new VeilVaultBacktest(
            VeilVaultHook(dep.readAddress(".hook")), brevisRequest, vkHash, IPoolManager(dep.readAddress(".poolManager")), step
        );
        backtest.setReferencePool(refKey);
        vm.stopBroadcast();

        vm.writeJson(vm.toString(address(backtest)), path, ".backtest");
        vm.writeJson(vm.toString(uint256(step)), path, ".backtestStep");
        vm.writeJson(vm.toString(brevisRequest), path, ".brevisRequest");
        console2.log("VeilVaultBacktest", address(backtest));
    }
}
