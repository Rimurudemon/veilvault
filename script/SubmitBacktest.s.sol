// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {stdJson} from "forge-std/StdJson.sol";

import {VeilVaultBacktest} from "../src/VeilVaultBacktest.sol";

/// @notice Records the samples in SAMPLES_FILE (made by script/fetch_samples.sh) on VeilVaultBacktest in
///         batches, then finalizes vault VAULT_ID's requested backtest for that window.
///
/// Env: SAMPLES_FILE, VAULT_ID (default 0), BATCH (default 8). Backtest address from deployments/<chainId>.json.
contract SubmitBacktest is Script {
    using stdJson for string;

    function run() external {
        string memory dep = vm.readFile(string.concat("deployments/", vm.toString(block.chainid), ".json"));
        VeilVaultBacktest backtest = VeilVaultBacktest(dep.readAddress(".backtest"));
        string memory f = vm.readFile(vm.envString("SAMPLES_FILE"));
        uint256 vaultId = vm.envOr("VAULT_ID", uint256(0));
        uint256 batch = vm.envOr("BATCH", uint256(8));

        bytes32 slot = f.readBytes32(".slot");
        uint32 start = uint32(f.readUint(".startBlock"));
        uint256 n = f.readUint(".count");

        vm.startBroadcast();
        for (uint256 i = 0; i < n; i += batch) {
            uint256 m = n - i < batch ? n - i : batch;
            VeilVaultBacktest.SampleProof[] memory ps = new VeilVaultBacktest.SampleProof[](m);
            for (uint256 j = 0; j < m; j++) {
                string memory k = string.concat(".samples[", vm.toString(i + j), "]");
                ps[j].blockNumber = f.readUint(string.concat(k, ".blockNumber"));
                ps[j].header = f.readBytes(string.concat(k, ".header"));
                ps[j].accountProof = f.readBytesArray(string.concat(k, ".accountProof"));
                ps[j].storageProof = f.readBytesArray(string.concat(k, ".storageProof"));
            }
            backtest.recordSamples(slot, ps);
        }
        backtest.finalizeFromHistory(vaultId, start);
        vm.stopBroadcast();

        VeilVaultBacktest.Result memory r = backtest.latest(vaultId);
        console2.log("in range (of samples-1):", r.inRangeCount);
        console2.log("max move (ticks):       ", r.maxMoveTicks);
        console2.log("total move (ticks):     ", r.sumMoveTicks);
    }
}
