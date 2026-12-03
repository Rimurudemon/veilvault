// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Script, console2} from "forge-std/Script.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolManager} from "@uniswap/v4-core/src/PoolManager.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {PoolModifyLiquidityTest} from "@uniswap/v4-core/src/test/PoolModifyLiquidityTest.sol";
import {PoolSwapTest} from "@uniswap/v4-core/src/test/PoolSwapTest.sol";
import {HookMiner} from "@uniswap/v4-periphery/src/utils/HookMiner.sol";

import {VeilVaultHook} from "../src/VeilVaultHook.sol";
import {VeilVaultBacktest} from "../src/VeilVaultBacktest.sol";

/// @notice Deploys a complete VeilVault demo:
///  - two test tokens (minted to the deployer),
///  - the VeilVault hook at a mined address whose low bits are its permissions,
///  - a VeilVault pool and a plain reference pool for the same pair (with liquidity),
///  - Uniswap's test routers for swaps and liquidity,
///  - a vault (curator = deployer) with a first deposit, and one demo swap,
///  - the Brevis backtest receiver, with the reference pool registered.
/// Addresses go to deployments/<chainId>.json.
///
/// Env:
///   POOL_MANAGER    existing v4 PoolManager (unset: deploy a fresh one, for a local chain)
///   BREVIS_REQUEST  Brevis's BrevisRequest contract on this chain (default: none, the receiver then
///                   cannot be called until redeployed with one)
///   BACKTEST_STEP   blocks between backtest samples (default 100)
///
///   forge script script/DeployVeilVault.s.sol --rpc-url <rpc> --private-key <key> --broadcast
contract DeployVeilVault is Script {
    using stdJson for string;
    using PoolIdLibrary for PoolKey;

    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    uint160 constant SQRT_PRICE_1_1 = 79228162514264337593543950336;

    struct Deployed {
        IPoolManager manager;
        MockERC20 token0;
        MockERC20 token1;
        VeilVaultHook hook;
        PoolModifyLiquidityTest liquidityRouter;
        PoolSwapTest swapRouter;
        PoolKey vaultKey;
        PoolKey refKey;
        uint256 vaultId;
        VeilVaultBacktest backtest;
    }

    Deployed internal d;

    function run() external {
        address managerAddr = vm.envOr("POOL_MANAGER", address(0));
        address brevisRequest = vm.envOr("BREVIS_REQUEST", address(0));
        uint32 step = uint32(vm.envOr("BACKTEST_STEP", uint256(100)));
        bytes32 vkHash = vm.readFile("circuit/artifacts/backtest_circuit.json").readBytes32(".appVkHash");

        vm.startBroadcast();
        d.manager = managerAddr == address(0) ? IPoolManager(address(new PoolManager(msg.sender))) : IPoolManager(managerAddr);
        _tokensAndRouters(msg.sender);
        _hook();
        _pools();
        _vault();
        _demoSwaps();
        // Brevis backtest receiver.
        d.backtest = new VeilVaultBacktest(d.hook, brevisRequest, vkHash, d.manager, step);
        d.backtest.setReferencePool(d.refKey);
        vm.stopBroadcast();

        _write(d, brevisRequest, vkHash, step);
    }

    function _tokensAndRouters(address me) internal {
        // Tokens, sorted so token0 < token1.
        MockERC20 a = new MockERC20("VeilVault Test WETH", "vvWETH", 18);
        MockERC20 b = new MockERC20("VeilVault Test USD", "vvUSD", 18);
        (d.token0, d.token1) = address(a) < address(b) ? (a, b) : (b, a);
        d.token0.mint(me, 1_000_000e18);
        d.token1.mint(me, 1_000_000e18);
        d.liquidityRouter = new PoolModifyLiquidityTest(d.manager);
        d.swapRouter = new PoolSwapTest(d.manager);
        _approve(address(d.liquidityRouter));
        _approve(address(d.swapRouter));
    }

    function _approve(address spender) internal {
        d.token0.approve(spender, type(uint256).max);
        d.token1.approve(spender, type(uint256).max);
    }

    function _hook() internal {
        // Hook at an address whose low bits encode beforeAddLiquidity + beforeSwap.
        uint160 flags = uint160(Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG);
        (address hookAddr, bytes32 salt) =
            HookMiner.find(CREATE2_DEPLOYER, flags, type(VeilVaultHook).creationCode, abi.encode(d.manager));
        d.hook = new VeilVaultHook{salt: salt}(d.manager);
        require(address(d.hook) == hookAddr, "hook address mismatch");
        _approve(address(d.hook));
    }

    function _pools() internal {
        Currency c0 = Currency.wrap(address(d.token0));
        Currency c1 = Currency.wrap(address(d.token1));
        // VeilVault pool (all liquidity comes from vaults).
        d.vaultKey = PoolKey(c0, c1, 3000, 60, IHooks(address(d.hook)));
        d.manager.initialize(d.vaultKey, SQRT_PRICE_1_1);
        // Reference pool: same pair, no hook, its own liquidity. The backtest reads its price history.
        d.refKey = PoolKey(c0, c1, 500, 10, IHooks(address(0)));
        d.manager.initialize(d.refKey, SQRT_PRICE_1_1);
        d.liquidityRouter.modifyLiquidity(
            d.refKey, ModifyLiquidityParams({tickLower: -1000, tickUpper: 1000, liquidityDelta: 100_000e18, salt: 0}), ""
        );
    }

    function _vault() internal {
        // A vault, curated by the deployer, with a first deposit.
        VeilVaultHook.Mandate memory m = VeilVaultHook.Mandate({
            maxWidthTicks: 1200,
            maxCenterDistanceTicks: 600,
            maxBandWidthTicks: 120,
            maxBlockDeviationTicks: 30,
            minCommitDelay: 5 minutes,
            executionWindow: 1 hours,
            minMoveInterval: 5 minutes,
            performanceFeeBps: 2000,
            feePeriod: 1 days
        });
        d.vaultId = d.hook.createVault(d.vaultKey, m, -600, 600);
        d.hook.deposit(d.vaultId, 1_000e18, 1_000e18, 0);
    }

    function _demoSwaps() internal {
        // One swap through the vault's liquidity, and one on the reference pool.
        PoolSwapTest.TestSettings memory ts = PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false});
        d.swapRouter.swap(
            d.vaultKey,
            SwapParams({zeroForOne: true, amountSpecified: -1e18, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            ts,
            ""
        );
        d.swapRouter.swap(
            d.refKey,
            SwapParams({zeroForOne: false, amountSpecified: -1e18, sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1}),
            ts,
            ""
        );
    }

    function _write(Deployed memory d, address brevisRequest, bytes32 vkHash, uint32 step) internal {
        string memory o = "deployment";
        o.serialize("chainId", block.chainid);
        o.serialize("poolManager", address(d.manager));
        o.serialize("token0", address(d.token0));
        o.serialize("token1", address(d.token1));
        o.serialize("hook", address(d.hook));
        o.serialize("liquidityRouter", address(d.liquidityRouter));
        o.serialize("swapRouter", address(d.swapRouter));
        o.serialize("vaultPoolId", PoolId.unwrap(d.vaultKey.toId()));
        o.serialize("referencePoolId", PoolId.unwrap(d.refKey.toId()));
        o.serialize("vaultId", d.vaultId);
        o.serialize("backtest", address(d.backtest));
        o.serialize("brevisRequest", brevisRequest);
        o.serialize("backtestStep", uint256(step));
        string memory json = o.serialize("backtestVkHash", vkHash);
        string memory path = string.concat("deployments/", vm.toString(block.chainid), ".json");
        vm.writeJson(json, path);

        console2.log("PoolManager      ", address(d.manager));
        console2.log("VeilVaultHook    ", address(d.hook));
        console2.log("VeilVaultBacktest", address(d.backtest));
        console2.log("vaultId          ", d.vaultId);
        console2.log("written to       ", path);
    }
}
