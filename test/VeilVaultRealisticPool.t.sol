// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core-test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {VeilVaultHook} from "../src/VeilVaultHook.sol";
import {VaultMath} from "../src/libraries/VaultMath.sol";

/// @notice The same flows on a realistic pool: an 18-decimal token (WETH) against a 6-decimal token
///         (USDC) at ~$2,000, i.e. far from tick 0 (tick ~ +/-200,000) with very unequal raw amounts.
contract VeilVaultRealisticPoolTest is Test, Deployers {
    using StateLibrary for *;

    VeilVaultHook hook;
    PoolId poolId;
    MockERC20 weth;
    MockERC20 usdc;
    bool wethIs0;
    int24 T; // aligned tick for ~$2,000

    address curator = makeAddr("curator");
    address alice = makeAddr("alice");
    bytes32 constant SALT = keccak256("salt");
    uint256 vaultId;

    function setUp() public {
        deployFreshManagerAndRouters();
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        wethIs0 = address(weth) < address(usdc);
        (currency0, currency1) = wethIs0
            ? (Currency.wrap(address(weth)), Currency.wrap(address(usdc)))
            : (Currency.wrap(address(usdc)), Currency.wrap(address(weth)));
        // price = token1 per token0 in raw units. WETH->USDC: 2000e6/1e18 = 2e-9 => tick ~ -200,311.
        T = wethIs0 ? int24(-200340) : int24(200340);

        address flags = address(uint160(Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG) ^ (0x5555 << 144));
        deployCodeTo("VeilVaultHook.sol:VeilVaultHook", abi.encode(manager), flags);
        hook = VeilVaultHook(flags);
        (key, poolId) = initPool(currency0, currency1, IHooks(address(hook)), 3000, TickMath.getSqrtPriceAtTick(T));

        VeilVaultHook.Mandate memory m;
        m.maxWidthTicks = 2400;
        m.maxCenterDistanceTicks = 1200;
        m.maxBandWidthTicks = 240;
        m.maxBlockDeviationTicks = 60;
        m.minCommitDelay = 1 hours;
        m.executionWindow = 1 days;
        m.minMoveInterval = 1 hours;
        m.performanceFeeBps = 2000;
        vm.prank(curator);
        vaultId = hook.createVault(key, m, T - 600, T + 600);

        weth.mint(alice, 1_000e18);
        usdc.mint(alice, 10_000_000e6);
        vm.startPrank(alice);
        weth.approve(address(hook), type(uint256).max);
        usdc.approve(address(hook), type(uint256).max);
        vm.stopPrank();
        weth.mint(address(this), 1_000e18);
        usdc.mint(address(this), 10_000_000e6);
        weth.approve(address(swapRouter), type(uint256).max);
        usdc.approve(address(swapRouter), type(uint256).max);
    }

    function _amounts(uint256 wethAmt, uint256 usdcAmt) internal view returns (uint256 a0, uint256 a1) {
        return wethIs0 ? (wethAmt, usdcAmt) : (usdcAmt, wethAmt);
    }

    function _value(uint256 a0, uint256 a1) internal view returns (uint256) {
        (uint160 p,,,) = manager.getSlot0(poolId);
        return VaultMath.valueInToken1(a0, a1, p);
    }

    function test_realisticPool_fullLifecycle() public {
        // Alice deposits 10 WETH + 20,000 USDC (about $40,000).
        (uint256 a0, uint256 a1) = _amounts(10e18, 20_000e6);
        uint256 valueIn = _value(a0, a1);
        vm.prank(alice);
        (uint256 shares,,) = hook.deposit(vaultId, a0, a1, 0);
        assertEq(shares, valueIn - hook.MIN_SHARES(), "first-deposit shares = value in token1 units");
        assertGt(hook.getVault(vaultId).liquidity, 0);

        // A second, pro-rata deposit from the same LP works at this price scale.
        (a0, a1) = _amounts(1e18, 2_000e6);
        vm.prank(alice);
        (uint256 shares2,,) = hook.deposit(vaultId, a0, a1, 0);
        assertApproxEqRel(shares2, shares / 10, 0.01e18);

        // Some trading, then a hidden rebalance one range up.
        swap(key, true, wethIs0 ? -int256(1e18) : -int256(2_000e6), ZERO_BYTES);
        swap(key, false, wethIs0 ? -int256(2_000e6) : -int256(1e18), ZERO_BYTES);
        vm.roll(block.number + 1);
        (, int24 tick,,) = manager.getSlot0(poolId);
        int24 c = (tick / 60) * 60;
        VeilVaultHook.Plan memory p = VeilVaultHook.Plan(c, c + 1200, c - 120, c + 120);
        bytes32 h = hook.planHash(vaultId, 0, p, SALT);
        vm.prank(curator);
        hook.commit(vaultId, h);
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 1 hours);
        hook.reveal(vaultId, p, SALT);
        assertEq(hook.getVault(vaultId).tickLower, c);
        assertEq(hook.getVault(vaultId).tickUpper, c + 1200);
        assertGt(hook.getVault(vaultId).liquidity, 0);

        // Scoring produces sensible per-share values (~1 token1-unit per share at the start).
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 1 hours);
        vm.prank(curator);
        hook.commit(vaultId, keccak256("next"));
        VeilVaultHook.Record memory r = hook.getRecord(vaultId, 0);
        assertTrue(r.scored);
        assertApproxEqRel(r.navPerShareAtClose, 1e18, 0.02e18);
        assertApproxEqRel(r.holdPerShareAtClose, 1e18, 0.02e18);

        // Alice exits with ~ what she put in (small trading costs/fees either way).
        uint256 all = hook.sharesOf(vaultId, alice);
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(vaultId, all, 0, 0);
        (uint256 in0, uint256 in1) = _amounts(11e18, 22_000e6);
        assertApproxEqRel(_value(out0, out1), _value(in0, in1), 0.02e18);
    }
}
