// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Deployers} from "v4-core-test/utils/Deployers.sol";
import {MockERC20} from "solmate/src/test/utils/mocks/MockERC20.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {ModifyLiquidityParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";

import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {V4Quoter} from "@uniswap/v4-periphery/src/lens/V4Quoter.sol";
import {IV4Quoter} from "@uniswap/v4-periphery/src/interfaces/IV4Quoter.sol";

import {VeilVaultHook} from "../src/VeilVaultHook.sol";
import {VaultMath} from "../src/libraries/VaultMath.sol";

contract VeilVaultHookTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for *;

    VeilVaultHook hook;
    PoolId poolId;

    address curator = makeAddr("curator");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address searcher = makeAddr("searcher");

    uint256 vaultId;
    bytes32 constant SALT = keccak256("curator's secret salt");

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        address flags = address(uint160(Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG) ^ (0x4444 << 144));
        deployCodeTo("VeilVaultHook.sol:VeilVaultHook", abi.encode(manager), flags);
        hook = VeilVaultHook(flags);

        (key, poolId) = initPool(currency0, currency1, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);

        vm.prank(curator);
        vaultId = hook.createVault(key, _mandate(), -600, 600);

        _fund(alice, 1_000e18);
        _fund(bob, 1_000e18);
        _deposit(alice, 100e18, 100e18);
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------------------------------------

    function _mandate() internal pure returns (VeilVaultHook.Mandate memory m) {
        m.maxWidthTicks = 1200;
        m.maxCenterDistanceTicks = 600;
        m.maxBandWidthTicks = 120;
        m.maxBlockDeviationTicks = 30;
        m.minCommitDelay = 1 hours;
        m.executionWindow = 1 days;
        m.minMoveInterval = 1 hours;
        m.performanceFeeBps = 2000; // 20%
    }

    function _fund(address who, uint256 amount) internal {
        MockERC20(Currency.unwrap(currency0)).transfer(who, amount);
        MockERC20(Currency.unwrap(currency1)).transfer(who, amount);
        vm.startPrank(who);
        MockERC20(Currency.unwrap(currency0)).approve(address(hook), type(uint256).max);
        MockERC20(Currency.unwrap(currency1)).approve(address(hook), type(uint256).max);
        vm.stopPrank();
    }

    function _deposit(address who, uint256 a0, uint256 a1) internal returns (uint256 shares) {
        vm.prank(who);
        (shares,,) = hook.deposit(vaultId, a0, a1, 0);
    }

    function _plan(int24 lo, int24 hi, int24 bandLo, int24 bandHi) internal pure returns (VeilVaultHook.Plan memory) {
        return VeilVaultHook.Plan({tickLower: lo, tickUpper: hi, bandLowerTick: bandLo, bandUpperTick: bandHi});
    }

    function _commit(VeilVaultHook.Plan memory p) internal returns (uint256 planId) {
        planId = hook.getVault(vaultId).planCount;
        bytes32 h = hook.planHash(vaultId, planId, p, SALT);
        vm.prank(curator);
        hook.commit(vaultId, h);
    }

    function _tick() internal view returns (int24 t) {
        (, t,,) = manager.getSlot0(poolId);
    }

    function _nextBlock(uint256 dt) internal {
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + dt);
    }

    /// Default plan: move from [-600,600] to [0,1200], valid while price stays within [-60,60].
    function _defaultPlan() internal pure returns (VeilVaultHook.Plan memory) {
        return _plan(0, 1200, -60, 60);
    }

    // ---------------------------------------------------------------------------------------------
    // The hook does real work: liquidity gating and the block-start tick
    // ---------------------------------------------------------------------------------------------

    function test_outsideLiquidityIsBlocked() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                address(hook),
                IHooks.beforeAddLiquidity.selector,
                abi.encodeWithSelector(VeilVaultHook.LiquidityOnlyViaVault.selector),
                abi.encodeWithSelector(Hooks.HookCallFailed.selector)
            )
        );
        modifyLiquidityRouter.modifyLiquidity(key, LIQUIDITY_PARAMS, ZERO_BYTES);
    }

    function test_beforeSwapRecordsBlockStartTick() public {
        int24 before = _tick();
        swap(key, true, -1e18, ZERO_BYTES);
        swap(key, true, -1e18, ZERO_BYTES);
        (uint64 bn, int24 t) = hook.blockStartTick(poolId);
        assertEq(bn, block.number);
        assertEq(t, before, "records the tick before the block's first swap");
        assertLt(_tick(), before);
    }

    // ---------------------------------------------------------------------------------------------
    // Deposits & withdrawals
    // ---------------------------------------------------------------------------------------------

    /// Routers can quote a VeilVault pool: Uniswap's own V4Quoter returns exactly what the swap then pays out.
    function test_routerQuoterQuotesVaultPool() public {
        V4Quoter quoter = new V4Quoter(manager);
        for (uint256 i = 0; i < 2; i++) {
            bool zeroForOne = i == 0;
            (uint256 quoted,) = quoter.quoteExactInputSingle(
                IV4Quoter.QuoteExactSingleParams({poolKey: key, zeroForOne: zeroForOne, exactAmount: 1e18, hookData: ""})
            );
            BalanceDelta d = swap(key, zeroForOne, -1e18, "");
            uint256 received = uint256(uint128(zeroForOne ? d.amount1() : d.amount0()));
            assertGt(quoted, 0);
            assertEq(quoted, received, "quote != swap result");
        }
    }

    function test_depositDeploysLiquidity() public view {
        VeilVaultHook.Vault memory v = hook.getVault(vaultId);
        assertGt(v.liquidity, 0);
        assertEq(hook.sharesOf(vaultId, alice) + hook.MIN_SHARES(), v.totalShares);
        // Position is owned by the hook with salt = vaultId.
        (uint128 liq,,) = manager.getPositionInfo(poolId, address(hook), -600, 600, bytes32(vaultId));
        assertEq(liq, v.liquidity);
    }

    function test_secondDepositorGetsProportionalShares() public {
        uint256 aliceShares = hook.sharesOf(vaultId, alice);
        uint256 bobShares = _deposit(bob, 50e18, 50e18);
        assertApproxEqRel(bobShares, aliceShares / 2, 1e15); // within 0.1%
    }

    function test_withdrawReturnsTokens() public {
        uint256 shares = hook.sharesOf(vaultId, alice);
        uint256 b0 = currency0.balanceOf(alice);
        uint256 b1 = currency1.balanceOf(alice);
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(vaultId, shares, 0, 0);
        assertApproxEqAbs(out0, 100e18, 1e6);
        assertApproxEqAbs(out1, 100e18, 1e6);
        assertEq(currency0.balanceOf(alice) - b0, out0);
        assertEq(currency1.balanceOf(alice) - b1, out1);
        assertEq(hook.sharesOf(vaultId, alice), 0);
    }

    /// After every LP has left (only the locked MIN_SHARES remain), the vault must still accept deposits.
    function test_depositWorksAfterEveryoneWithdrew() public {
        uint256 shares = hook.sharesOf(vaultId, alice);
        vm.prank(alice);
        hook.withdraw(vaultId, shares, 0, 0);
        assertEq(hook.getVault(vaultId).totalShares, hook.MIN_SHARES());

        uint256 bobShares = _deposit(bob, 10e18, 10e18);
        assertGt(bobShares, 0);
        uint256 b0 = currency0.balanceOf(bob);
        uint256 b1 = currency1.balanceOf(bob);
        vm.prank(bob);
        (uint256 out0, uint256 out1) = hook.withdraw(vaultId, bobShares, 0, 0);
        assertApproxEqRel(out0 + out1, 20e18, 1e15, "bob gets his deposit back");
        assertEq(currency0.balanceOf(bob) - b0 + currency1.balanceOf(bob) - b1, out0 + out1);
    }

    /// Same, when the vault was emptied while its range was out of range (one-sided dust).
    function test_depositWorksAfterEveryoneWithdrewOneSided() public {
        swap(key, true, -150e18, ZERO_BYTES); // price far below the range: vault is all token0
        uint256 shares = hook.sharesOf(vaultId, alice);
        vm.prank(alice);
        hook.withdraw(vaultId, shares, 0, 0);
        uint256 bobShares = _deposit(bob, 10e18, 10e18);
        assertGt(bobShares, 0);
    }

    function test_feesEarnedFlowToLPs() public {
        for (uint256 i; i < 10; i++) {
            swap(key, true, -5e18, ZERO_BYTES);
            swap(key, false, -5e18, ZERO_BYTES);
        }
        uint256 shares = hook.sharesOf(vaultId, alice);
        vm.prank(alice);
        (uint256 out0, uint256 out1) = hook.withdraw(vaultId, shares, 0, 0);
        // 0.3% fee on 50e18 of input in each direction => ~0.15e18 of each token in fees.
        assertGt(out0 + out1, 200e18 + 0.25e18, "LP got principal plus swap fees");
    }

    /// Depositing then withdrawing straight away never makes a profit.
    function testFuzz_depositWithdrawNoFreeMoney(uint96 amount) public {
        uint256 a = bound(uint256(amount), 1e6, 300e18);
        uint256 b0 = currency0.balanceOf(bob);
        uint256 b1 = currency1.balanceOf(bob);
        uint256 shares = _deposit(bob, a, a);
        vm.prank(bob);
        hook.withdraw(vaultId, shares, 0, 0);
        assertLe(currency0.balanceOf(bob), b0);
        assertLe(currency1.balanceOf(bob), b1);
    }

    /// The hook always holds at least the idle tokens it owes its vaults.
    function testFuzz_idleIsBacked(uint96 amount, bool zeroForOne) public {
        uint256 a = bound(uint256(amount), 1e6, 300e18);
        _deposit(bob, a, a);
        swap(key, zeroForOne, -int256(a / 10 + 1), ZERO_BYTES);
        uint256 bobShares = hook.sharesOf(vaultId, bob);
        vm.prank(bob);
        hook.withdraw(vaultId, bobShares, 0, 0);
        VeilVaultHook.Vault memory v = hook.getVault(vaultId);
        assertGe(currency0.balanceOf(address(hook)), v.idle0);
        assertGe(currency1.balanceOf(address(hook)), v.idle1);
    }

    // ---------------------------------------------------------------------------------------------
    // Commit -> reveal & execute
    // ---------------------------------------------------------------------------------------------

    function test_commitRevealMovesRange() public {
        VeilVaultHook.Plan memory p = _defaultPlan();
        uint256 planId = _commit(p);

        VeilVaultHook.Record memory r = hook.getRecord(vaultId, planId);
        assertEq(uint8(r.status), uint8(VeilVaultHook.Status.Committed));
        assertEq(r.tickLower, 0, "nothing about the range is stored before reveal");
        assertEq(r.tickUpper, 0);

        _nextBlock(1 hours);
        hook.reveal(vaultId, p, SALT);

        VeilVaultHook.Vault memory v = hook.getVault(vaultId);
        assertEq(v.tickLower, 0);
        assertEq(v.tickUpper, 1200);
        assertGt(v.liquidity, 0);
        (uint128 oldLiq,,) = manager.getPositionInfo(poolId, address(hook), -600, 600, bytes32(vaultId));
        assertEq(oldLiq, 0, "old position fully removed");

        r = hook.getRecord(vaultId, planId);
        assertEq(uint8(r.status), uint8(VeilVaultHook.Status.Executed));
        assertEq(r.tickLower, 0);
        assertEq(r.tickUpper, 1200);
        assertEq(v.executedCount, 1);
    }

    function test_anyoneWithThePlanCanReveal() public {
        VeilVaultHook.Plan memory p = _defaultPlan();
        _commit(p);
        _nextBlock(1 hours);
        vm.prank(makeAddr("privateRelayer"));
        hook.reveal(vaultId, p, SALT);
        assertEq(hook.getVault(vaultId).tickLower, 0);
    }

    function test_onlyCuratorCommits() public {
        vm.prank(searcher);
        vm.expectRevert(VeilVaultHook.NotCurator.selector);
        hook.commit(vaultId, bytes32(uint256(1)));
    }

    function test_oneCommitmentAtATime() public {
        _commit(_defaultPlan());
        vm.prank(curator);
        vm.expectRevert(VeilVaultHook.PlanPending.selector);
        hook.commit(vaultId, bytes32(uint256(1)));
    }

    function test_revealTooEarly() public {
        VeilVaultHook.Plan memory p = _defaultPlan();
        _commit(p);
        _nextBlock(1 hours - 1);
        vm.expectRevert(VeilVaultHook.TooEarly.selector);
        hook.reveal(vaultId, p, SALT);
    }

    function test_revealTooLate() public {
        VeilVaultHook.Plan memory p = _defaultPlan();
        _commit(p);
        _nextBlock(1 hours + 1 days + 1);
        vm.expectRevert(VeilVaultHook.TooLate.selector);
        hook.reveal(vaultId, p, SALT);
    }

    function test_cannotSwapInADifferentPlan() public {
        _commit(_defaultPlan());
        _nextBlock(1 hours);
        // Same salt, different range: the fingerprint doesn't match.
        vm.expectRevert(VeilVaultHook.HashMismatch.selector);
        hook.reveal(vaultId, _plan(-1200, 0, -60, 60), SALT);
        // Right plan, wrong salt.
        vm.expectRevert(VeilVaultHook.HashMismatch.selector);
        hook.reveal(vaultId, _defaultPlan(), bytes32(uint256(123)));
    }

    function test_commitmentCannotBeReplayedInAnotherVault() public {
        VeilVaultHook.Plan memory p = _defaultPlan();
        bytes32 h0 = hook.planHash(vaultId, 0, p, SALT);
        vm.prank(curator);
        uint256 other = hook.createVault(key, _mandate(), -600, 600);
        assertTrue(h0 != hook.planHash(other, 0, p, SALT));
        assertTrue(h0 != hook.planHash(vaultId, 1, p, SALT));
    }

    // ---------------------------------------------------------------------------------------------
    // Expiry: nothing can be hidden
    // ---------------------------------------------------------------------------------------------

    function test_expiredPlansStayOnTheRecord() public {
        _commit(_defaultPlan());
        _nextBlock(1 hours + 1 days);
        vm.prank(searcher);
        vm.expectRevert(VeilVaultHook.NotExpiredYet.selector);
        hook.expire(vaultId);

        _nextBlock(1);
        vm.prank(searcher); // anyone can expire it once the window has passed
        hook.expire(vaultId);
        assertEq(uint8(hook.getRecord(vaultId, 0).status), uint8(VeilVaultHook.Status.Expired));
        assertEq(hook.getVault(vaultId).expiredCount, 1);

        vm.expectRevert(VeilVaultHook.NoPendingPlan.selector);
        hook.reveal(vaultId, _defaultPlan(), SALT);
    }

    function test_curatorCanAbandonButItCounts() public {
        _commit(_defaultPlan());
        vm.prank(curator);
        hook.expire(vaultId);
        assertEq(hook.getVault(vaultId).expiredCount, 1);
        // And can then commit a new plan.
        _commit(_plan(-1200, 0, -60, 60));
        assertEq(hook.getVault(vaultId).planCount, 2);
    }

    // ---------------------------------------------------------------------------------------------
    // Mandate (the LPs' rules)
    // ---------------------------------------------------------------------------------------------

    function test_mandate_rangeTooWide() public {
        VeilVaultHook.Plan memory p = _plan(-1200, 1200, -60, 60);
        _commit(p);
        _nextBlock(1 hours);
        vm.expectRevert(VeilVaultHook.RangeTooWide.selector);
        hook.reveal(vaultId, p, SALT);
    }

    function test_mandate_rangeTooFarFromPrice() public {
        VeilVaultHook.Plan memory p = _plan(600, 1800, -60, 60); // centre 1200, price at 0
        _commit(p);
        _nextBlock(1 hours);
        vm.expectRevert(VeilVaultHook.RangeTooFarFromPrice.selector);
        hook.reveal(vaultId, p, SALT);
    }

    function test_mandate_bandTooWide() public {
        VeilVaultHook.Plan memory p = _plan(0, 1200, -6000, 6000); // a useless "anything goes" band
        _commit(p);
        _nextBlock(1 hours);
        vm.expectRevert(VeilVaultHook.BandTooWide.selector);
        hook.reveal(vaultId, p, SALT);
    }

    function test_mandate_minMoveInterval() public {
        VeilVaultHook.Plan memory p = _defaultPlan();
        _commit(p);
        _nextBlock(1 hours);
        hook.reveal(vaultId, p, SALT);

        VeilVaultHook.Plan memory p2 = _plan(-600, 600, -60, 60);
        VeilVaultHook.Mandate memory m = _mandate();
        // Use a vault whose minMoveInterval is longer than the commit delay.
        m.minMoveInterval = 3 hours;
        vm.prank(curator);
        uint256 v2 = hook.createVault(key, m, -600, 600);
        uint256 saved = vaultId;
        vaultId = v2;
        _deposit(bob, 10e18, 10e18);
        _commit(p);
        _nextBlock(1 hours);
        hook.reveal(vaultId, p, SALT);
        _commit(p2);
        _nextBlock(1 hours);
        vm.expectRevert(VeilVaultHook.TooEarly.selector);
        hook.reveal(vaultId, p2, SALT);
        _nextBlock(2 hours);
        hook.reveal(vaultId, p2, SALT);
        vaultId = saved;
    }

    // ---------------------------------------------------------------------------------------------
    // MEV protection
    // ---------------------------------------------------------------------------------------------

    /// A searcher who pushes the price before the reveal makes the plan refuse to run.
    function test_priceBandStopsManipulatedExecution() public {
        VeilVaultHook.Plan memory p = _defaultPlan(); // band [-60, 60]
        _commit(p);
        _nextBlock(1 hours);

        // Searcher pushes the price well outside the committed band (in the previous block, so the
        // in-block guard alone wouldn't catch it).
        swap(key, false, -20e18, ZERO_BYTES);
        assertGt(_tick(), 60);
        _nextBlock(12);

        vm.expectRevert(VeilVaultHook.PriceOutsideBand.selector);
        hook.reveal(vaultId, p, SALT);
    }

    /// Same-block sandwich: a small push that stays inside the band but moves more than the
    /// mandate allows within one block is rejected.
    function test_inBlockGuardStopsSandwich() public {
        VeilVaultHook.Plan memory p = _defaultPlan(); // band [-60, 60], max in-block move 30 ticks
        _commit(p);
        _nextBlock(1 hours);

        swap(key, false, -6e18, ZERO_BYTES); // front-run leg, same block as the reveal
        int24 t = _tick();
        assertGt(t, 30);
        assertLe(t, 60, "still inside the band");

        vm.expectRevert(VeilVaultHook.PriceMovedInBlock.selector);
        hook.reveal(vaultId, p, SALT);

        // Next block, the moved price is the new baseline: the plan can run (price still in band).
        _nextBlock(12);
        hook.reveal(vaultId, p, SALT);
        assertEq(hook.getVault(vaultId).tickLower, 0);
    }

    /// Attack: push the price, make a tiny deposit so the vault's idle tokens get added at the bad
    /// price, then swap back through that liquidity. Compared with the same swaps *without* the
    /// deposit, existing LPs must not be worse off.
    function test_depositCannotBeUsedToDumpIdleAtBadPrice() public {
        // Move the vault to [0,1200] at tick 0: almost all of its token1 is now idle.
        VeilVaultHook.Plan memory p = _defaultPlan();
        _commit(p);
        _nextBlock(1 hours);
        hook.reveal(vaultId, p, SALT);
        assertGt(hook.getVault(vaultId).idle1, 50e18, "token1 sits idle");
        _fund(searcher, 1_000e18);
        (uint160 refPrice,,,) = manager.getSlot0(poolId);

        uint256 snap = vm.snapshotState();
        uint256 control = _attackAndValue(false, refPrice);
        vm.revertToState(snap);
        uint256 attacked = _attackAndValue(true, refPrice);

        assertGe(attacked, control * 9999 / 10_000, "existing LPs lost value to the deposit trick");
    }

    /// Push price up, (optionally) dust-deposit, swap back; return the value per *original* share at refPrice.
    function _attackAndValue(bool withDeposit, uint160 refPrice) internal returns (uint256) {
        uint256 supplyBefore = hook.getVault(vaultId).totalShares;
        swap(key, false, -150e18, ZERO_BYTES); // push the price above the vault's range
        assertGt(_tick(), 1200);
        uint256 dustShares;
        if (withDeposit) {
            vm.prank(searcher);
            (dustShares,,) = hook.deposit(vaultId, 1e18, 1e18, 0);
            assertGt(dustShares, 0, "the attacker's deposit went through");
        }
        swap(key, true, -150e18, ZERO_BYTES); // swap back down through the vault's liquidity
        (uint256 t0, uint256 t1) = hook.vaultTotals(vaultId);
        uint256 value = VaultMath.valueInToken1(t0, t1, refPrice);
        // Value attributable to the original shares (the attacker's new shares are excluded).
        return value * supplyBefore / (supplyBefore + dustShares);
    }

    // ---------------------------------------------------------------------------------------------
    // Track record, benchmark and performance fee
    // ---------------------------------------------------------------------------------------------

    function _churn(uint256 rounds) internal {
        for (uint256 i; i < rounds; i++) {
            swap(key, true, -5e18, ZERO_BYTES);
            swap(key, false, -5e18, ZERO_BYTES);
        }
    }

    function test_scoringAndPerformanceFee() public {
        // Plan 0: committed now; period 0 runs until the next commit.
        VeilVaultHook.Plan memory p = _plan(-600, 600, -60, 60);
        _commit(p);
        _nextBlock(1 hours);
        hook.reveal(vaultId, p, SALT);

        // Fee income with the price ending roughly where it started => vault beats "just hold".
        _churn(20);
        _nextBlock(1 hours);

        uint256 curatorSharesBefore = hook.sharesOf(vaultId, curator);
        _commit(p); // closes and scores period 0
        VeilVaultHook.Record memory r = hook.getRecord(vaultId, 0);
        assertTrue(r.scored);
        assertGt(r.navPerShareAtClose, r.holdPerShareAtClose, "beat the hold benchmark");
        assertGt(r.feeShares, 0);
        assertEq(hook.sharesOf(vaultId, curator) - curatorSharesBefore, r.feeShares);

        // The fee is 20% of the outperformance: curator's slice is worth ~20% of (nav - hold) per share.
        VeilVaultHook.Vault memory v = hook.getVault(vaultId);
        uint256 excessTotal = (r.navPerShareAtClose - r.holdPerShareAtClose) * (v.totalShares - r.feeShares) / 1e18;
        uint256 feeValue = r.feeShares * hook.navPerShare(vaultId) / 1e18;
        assertApproxEqRel(feeValue, excessTotal * 2000 / 10_000, 1e15);
        assertGt(v.highWaterMark, 0);
    }

    function test_noFeeWithoutOutperformance() public {
        VeilVaultHook.Plan memory p = _plan(-600, 600, -60, 60);
        _commit(p);
        _nextBlock(1 hours);
        hook.reveal(vaultId, p, SALT);

        // A one-way price move and no round trips: impermanent loss, vault trails "just hold".
        swap(key, true, -15e18, ZERO_BYTES);
        _nextBlock(1 hours);
        _commit(_plan(-1200, 0, -600, -480));
        VeilVaultHook.Record memory r = hook.getRecord(vaultId, 0);
        assertLt(r.navPerShareAtClose, r.holdPerShareAtClose);
        assertEq(r.feeShares, 0);
        assertEq(hook.sharesOf(vaultId, curator), 0);
    }

    function test_highWaterMarkPreventsDoubleCharging() public {
        VeilVaultHook.Plan memory p = _plan(-600, 600, -60, 60);
        _commit(p);
        _nextBlock(1 hours);
        hook.reveal(vaultId, p, SALT);
        _churn(20);
        _nextBlock(1 hours);
        _commit(p); // period 0 scored, fee charged, high-water mark set
        uint256 hwm = hook.getVault(vaultId).highWaterMark;

        // Period 1: no activity. Value per share stays at the high-water mark => no new fee.
        _nextBlock(1 hours);
        hook.reveal(vaultId, p, SALT);
        _nextBlock(1 hours);
        _commit(p);
        assertEq(hook.getRecord(vaultId, 1).feeShares, 0);
        assertEq(hook.getVault(vaultId).highWaterMark, hwm);
    }

    /// Regression: a period committed while the vault was empty must not pay the curator a share of
    /// every later deposit (its "just hold" snapshot is zero).
    function test_noFeeForPeriodStartedOnEmptyVault() public {
        vm.prank(curator);
        uint256 empty = hook.createVault(key, _mandate(), -600, 600);
        uint256 saved = vaultId;
        vaultId = empty;
        VeilVaultHook.Plan memory p = _plan(-600, 600, -60, 60);
        _commit(p); // period 0 starts while the vault has no shares
        _deposit(bob, 100e18, 100e18);
        vm.prank(curator);
        hook.expire(vaultId);
        _churn(10);
        _nextBlock(1 hours);
        _commit(p); // closes period 0
        VeilVaultHook.Record memory r = hook.getRecord(vaultId, 0);
        assertTrue(r.scored);
        // Only a slice of the fee income earned since the deposit, never a slice of the deposit itself.
        assertLt(r.feeShares * 1000, hook.getVault(vaultId).totalShares, "fee is < 0.1% of the vault");
        vaultId = saved;
    }

    /// A losing stretch is not forgotten: committing again after a loss does not reset the fee benchmark.
    function test_lossIsNotWipedByRecommitting() public {
        VeilVaultHook.Plan memory p = _plan(-600, 600, -60, 60);
        _commit(p);
        _nextBlock(1 hours);
        hook.reveal(vaultId, p, SALT);

        // Period 0: one-way move => the vault trails "just hold" (impermanent loss).
        swap(key, true, -40e18, ZERO_BYTES);
        _nextBlock(1 hours);
        int24 t = _tick();
        int24 c = (t / 60) * 60;
        VeilVaultHook.Plan memory p1 = _plan(c - 600, c + 600, c - 60, c + 60);
        _commit(p1); // closes period 0 with a loss vs. hold
        assertEq(hook.getRecord(vaultId, 0).feeShares, 0);

        // Period 1: some fee income, measured from the *new* commit it would look like a win...
        _churn(1);
        _nextBlock(1 hours);
        vm.prank(curator);
        hook.expire(vaultId); // curator abandons p1 (counts against them)
        _commit(p1); // closes period 1
        VeilVaultHook.Record memory r1 = hook.getRecord(vaultId, 1);
                assertGt(r1.navPerShareAtClose, r1.holdPerShareAtClose, "period 1 alone beat its own snapshot");
        // ...but the fee benchmark still remembers period 0's loss, so no fee is due.
        assertEq(r1.feeShares, 0, "earlier loss must be made up first");
        assertEq(hook.sharesOf(vaultId, curator), 0);
    }

    /// Splitting time into many short commit/abandon periods must not earn more fees than one long period.
    function test_splittingPeriodsDoesNotPayMore() public {
        // Two vaults in the same pool, same range, same deposit: they see identical trading.
        address curatorB = makeAddr("curatorB");
        vm.prank(curatorB);
        uint256 vB = hook.createVault(key, _mandate(), -600, 600);
        vm.prank(bob);
        hook.deposit(vB, 100e18, 100e18, 0);
        uint256 vA = vaultId;
        VeilVaultHook.Plan memory p = _plan(-600, 600, -6000, 6000); // band unused (plans never run)

        // Both commit at the start.
        _commit(p);
        vm.prank(curatorB);
        hook.commit(vB, keccak256("b0"));

        // Trending market with fee income; curator B commits and abandons after every step.
        for (uint256 i; i < 6; i++) {
            swap(key, i % 2 == 0, -3e18, ZERO_BYTES); // alternate up and down legs of different size
            swap(key, i % 2 == 0, -int256(1e18 * (i + 1)), ZERO_BYTES);
            _churn(2);
            _nextBlock(1 hours);
            vm.startPrank(curatorB);
            hook.expire(vB);
            hook.commit(vB, keccak256(abi.encode("b", i)));
            vm.stopPrank();
        }
        // Curator A closes once at the end.
        vm.prank(curator);
        hook.expire(vA);
        _commit(p);

        uint256 feeA = hook.sharesOf(vA, curator) * 1e18 / hook.getVault(vA).totalShares;
        uint256 feeB = hook.sharesOf(vB, curatorB) * 1e18 / hook.getVault(vB).totalShares;
        assertLe(feeB, feeA + feeA / 100 + 1e12, "frequent re-committing must not earn materially more");
    }

    function test_feePeriodLimitsHowOftenFeesAreCharged() public {
        VeilVaultHook.Mandate memory m = _mandate();
        m.feePeriod = 7 days;
        vm.prank(curator);
        uint256 v2 = hook.createVault(key, m, -600, 600);
        uint256 saved = vaultId;
        vaultId = v2;
        _deposit(bob, 100e18, 100e18);
        VeilVaultHook.Plan memory p = _plan(-600, 600, -60, 60);
        _commit(p);
        _churn(10);
        _nextBlock(1 hours);
        vm.prank(curator);
        hook.expire(vaultId);
        _commit(p);
        assertEq(hook.getRecord(vaultId, 0).feeShares, 0, "too soon after the first deposit");
        _nextBlock(7 days);
        vm.prank(curator);
        hook.expire(vaultId);
        _commit(p);
        assertGt(hook.getRecord(vaultId, 1).feeShares, 0, "due once the fee period has passed");
        vaultId = saved;
    }

    function test_expiredPeriodsAreStillScored() public {
        VeilVaultHook.Plan memory p = _plan(-600, 600, -60, 60);
        _commit(p);
        _nextBlock(1 hours + 1 days + 1);
        hook.expire(vaultId);
        _churn(5);
        _nextBlock(1);
        _commit(p);
        VeilVaultHook.Record memory r = hook.getRecord(vaultId, 0);
        assertEq(uint8(r.status), uint8(VeilVaultHook.Status.Expired));
        assertTrue(r.scored, "the period after an abandoned plan is still measured");
    }

    // ---------------------------------------------------------------------------------------------
    // Many curators: switching
    // ---------------------------------------------------------------------------------------------

    function test_migrateBetweenCurators() public {
        address curator2 = makeAddr("curator2");
        vm.prank(curator2);
        uint256 v2 = hook.createVault(key, _mandate(), -300, 300);
        vm.prank(bob);
        hook.deposit(v2, 50e18, 50e18, 0);

        uint256 aliceShares = hook.sharesOf(vaultId, alice);
        uint256 b0 = currency0.balanceOf(alice);
        uint256 b1 = currency1.balanceOf(alice);
        vm.prank(alice);
        uint256 out = hook.migrate(vaultId, v2, aliceShares, 0);

        assertEq(hook.sharesOf(vaultId, alice), 0);
        assertEq(hook.sharesOf(v2, alice), out);
        assertGt(out, 0);
        // Leftovers that didn't fit the new vault's proportions came back to Alice; nothing was lost.
        uint256 back0 = currency0.balanceOf(alice) - b0;
        uint256 back1 = currency1.balanceOf(alice) - b1;
        (uint256 t0, uint256 t1) = hook.vaultTotals(v2);
        uint256 aliceSlice0 = t0 * out / hook.getVault(v2).totalShares;
        uint256 aliceSlice1 = t1 * out / hook.getVault(v2).totalShares;
        assertApproxEqRel(aliceSlice0 + back0 + aliceSlice1 + back1, 200e18, 1e15);
    }

    function test_migrateRequiresSamePair() public {
        (Currency c0, Currency c1) = deployMintAndApprove2Currencies();
        (PoolKey memory key2,) = initPool(c0, c1, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);
        vm.prank(curator);
        uint256 other = hook.createVault(key2, _mandate(), -600, 600);
        uint256 shares = hook.sharesOf(vaultId, alice);
        vm.prank(alice);
        vm.expectRevert(VeilVaultHook.CurrencyMismatch.selector);
        hook.migrate(vaultId, other, shares, 0);
    }
}
