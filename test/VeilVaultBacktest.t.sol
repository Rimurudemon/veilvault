// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {Deployers} from "v4-core-test/utils/Deployers.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

import {VeilVaultHook} from "../src/VeilVaultHook.sol";
import {VeilVaultBacktest} from "../src/VeilVaultBacktest.sol";

/// @notice Tests the on-chain half of the Brevis backtest. The proof itself is verified by Brevis's
///         BrevisRequest contract, which is simulated here by pranking as it.
contract VeilVaultBacktestTest is Test, Deployers {
    using PoolIdLibrary for PoolKey;
    using stdJson for string;

    VeilVaultHook hook;
    VeilVaultBacktest backtest;
    PoolKey refKey;
    uint256 vaultId;

    address curator = makeAddr("curator");
    address brevisRequest = makeAddr("BrevisRequest");
    /// Our circuit's real verifying-key hash, from the PLONK setup in circuit/cmd/prove (Brevis's SRS),
    /// read from circuit/artifacts/backtest_circuit.json in setUp. On a live Brevis deployment the value
    /// BrevisRequest passes wraps this with Brevis's own circuit digests (see README).
    bytes32 VK;
    uint32 constant STEP = 300;
    uint24 constant WIDTH = 1200;

    function setUp() public {
        VK = vm.readFile("circuit/artifacts/backtest_circuit.json").readBytes32(".appVkHash");
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();
        address flags = address(uint160(Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG) ^ (0x6666 << 144));
        deployCodeTo("VeilVaultHook.sol:VeilVaultHook", abi.encode(manager), flags);
        hook = VeilVaultHook(flags);
        (key,) = initPool(currency0, currency1, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);
        // The reference pool: same pair, no hook, deep "real" market.
        (refKey,) = initPool(currency0, currency1, IHooks(address(0)), 500, SQRT_PRICE_1_1);

        VeilVaultHook.Mandate memory m;
        m.maxWidthTicks = WIDTH;
        m.maxCenterDistanceTicks = 600;
        m.maxBandWidthTicks = 120;
        m.maxBlockDeviationTicks = 30;
        m.minCommitDelay = 1 hours;
        m.executionWindow = 1 days;
        m.minMoveInterval = 1 hours;
        vm.prank(curator);
        vaultId = hook.createVault(key, m, -600, 600);

        backtest = new VeilVaultBacktest(hook, brevisRequest, VK, manager, STEP);
        backtest.setReferencePool(refKey); // admin = this test contract
        vm.roll(1_000_000);
    }

    function _start() internal view returns (uint32 s) {
        (s,) = backtest.currentWindow();
    }

    function _output(uint256 vid, address pm, bytes32 slot, uint32 start, uint32 step, uint16 n, uint24 width)
        internal
        pure
        returns (bytes memory)
    {
        return abi.encodePacked(
            uint64(vid), pm, slot, start, step, n, width,
            uint16(50), uint24(900), uint32(12_000), uint24(uint24(1 << 23) - 120), uint24((1 << 23) + 480)
        );
    }

    function _validOutput() internal view returns (bytes memory) {
        return _output(vaultId, address(manager), backtest.poolSlot(refKey.toId()), _start(), STEP, 64, WIDTH);
    }

    function _request() internal {
        backtest.requestBacktest(vaultId); // anyone can request
    }

    // ---------------------------------------------------------------------------------------------
    // Cross-language check: Solidity decodes exactly what the Go circuit model packs
    // ---------------------------------------------------------------------------------------------

    function test_decodesCircuitFixture() public view {
        string memory j = vm.readFile("test/fixtures/backtest_output.json");
        bytes memory out = j.readBytes(".output");
        VeilVaultBacktest.Decoded memory d = backtest.decode(out);
        assertEq(d.vaultId, j.readUint(".vaultId"));
        assertEq(d.poolManager, j.readAddress(".poolManager"));
        assertEq(d.poolSlot, j.readBytes32(".poolSlot"));
        assertEq(d.poolSlot, backtest.poolSlot(PoolId.wrap(j.readBytes32(".poolId"))), "slot formula matches");
        assertEq(d.startBlock, j.readUint(".startBlock"));
        assertEq(d.step, j.readUint(".step"));
        assertEq(d.samples, j.readUint(".samples"));
        assertEq(d.width, j.readUint(".width"));
        assertEq(d.inRangeCount, j.readUint(".inRange"));
        assertEq(d.maxMoveTicks, j.readUint(".maxMove"));
        assertEq(d.sumMoveTicks, j.readUint(".sumMove"));
        assertEq(int256(d.firstTick), j.readInt(".firstTick"));
        assertEq(int256(d.lastTick), j.readInt(".lastTick"));
    }

    // ---------------------------------------------------------------------------------------------
    // Happy path
    // ---------------------------------------------------------------------------------------------

    function test_requestThenVerifiedResultIsStored() public {
        _request();
        bytes memory out = _validOutput();
        vm.prank(brevisRequest);
        backtest.brevisCallback(VK, out);

        VeilVaultBacktest.Result memory r = backtest.latest(vaultId);
        assertEq(PoolId.unwrap(r.referencePool), PoolId.unwrap(refKey.toId()));
        assertEq(r.startBlock, _start());
        assertEq(r.endBlock, _start() + 63 * STEP);
        assertEq(r.width, WIDTH);
        assertEq(r.samples, 64);
        assertEq(r.inRangeCount, 50);
        assertEq(r.maxMoveTicks, 900);
        assertEq(r.sumMoveTicks, 12_000);
        assertEq(r.firstTick, -120);
        assertEq(r.lastTick, 480);
        assertEq(backtest.inRangeBps(vaultId), uint256(50) * 10_000 / 63);
    }

    function test_resultCannotBeReplayed() public {
        _request();
        bytes memory out = _validOutput();
        vm.startPrank(brevisRequest);
        backtest.brevisCallback(VK, out);
        vm.expectRevert(VeilVaultBacktest.NoSuchRequest.selector);
        backtest.brevisCallback(VK, out);
        vm.stopPrank();
    }

    // ---------------------------------------------------------------------------------------------
    // Callback checks
    // ---------------------------------------------------------------------------------------------

    function test_onlyBrevisCanDeliver() public {
        _request();
        bytes memory out = _validOutput();
        vm.expectRevert(VeilVaultBacktest.NotBrevis.selector);
        backtest.brevisCallback(VK, out);
    }

    function test_rejectsOtherCircuit() public {
        _request();
        bytes memory out = _validOutput();
        vm.prank(brevisRequest);
        vm.expectRevert(VeilVaultBacktest.WrongCircuit.selector);
        backtest.brevisCallback(keccak256("some other circuit"), out);
    }

    function test_rejectsUnrequestedWindow() public {
        _request();
        // A different (e.g. cherry-picked) start block than the curator requested.
        bytes memory out = _output(vaultId, address(manager), backtest.poolSlot(refKey.toId()), _start() - 1, STEP, 64, WIDTH);
        vm.prank(brevisRequest);
        vm.expectRevert(VeilVaultBacktest.NoSuchRequest.selector);
        backtest.brevisCallback(VK, out);
    }

    function test_rejectsOtherPool() public {
        _request();
        bytes memory out = _output(vaultId, address(manager), backtest.poolSlot(key.toId()), _start(), STEP, 64, WIDTH);
        vm.prank(brevisRequest);
        vm.expectRevert(VeilVaultBacktest.NoSuchRequest.selector);
        backtest.brevisCallback(VK, out);
    }

    function test_rejectsOtherManager() public {
        _request();
        bytes memory out = _output(vaultId, address(0xBEEF), backtest.poolSlot(refKey.toId()), _start(), STEP, 64, WIDTH);
        vm.prank(brevisRequest);
        vm.expectRevert(VeilVaultBacktest.WrongManager.selector);
        backtest.brevisCallback(VK, out);
    }

    function test_rejectsWrongStepSamplesOrWidth() public {
        _request();
        bytes32 slot = backtest.poolSlot(refKey.toId());
        bytes[3] memory outs = [
            _output(vaultId, address(manager), slot, _start(), STEP + 1, 64, WIDTH),
            _output(vaultId, address(manager), slot, _start(), STEP, 32, WIDTH),
            _output(vaultId, address(manager), slot, _start(), STEP, 64, WIDTH * 2) // a flattering wider range
        ];
        for (uint256 i; i < outs.length; i++) {
            vm.prank(brevisRequest);
            vm.expectRevert(VeilVaultBacktest.WrongParameters.selector);
            backtest.brevisCallback(VK, outs[i]);
        }
    }

    function test_rejectsBadLength() public {
        _request();
        bytes memory out = bytes.concat(_validOutput(), hex"00");
        vm.prank(brevisRequest);
        vm.expectRevert(VeilVaultBacktest.BadOutput.selector);
        backtest.brevisCallback(VK, out);
    }

    // ---------------------------------------------------------------------------------------------
    // Nothing the curator can choose: pool, window, width
    // ---------------------------------------------------------------------------------------------

    function test_windowIsFixedOnAGrid() public {
        (uint32 s, uint32 e) = backtest.currentWindow();
        assertEq(e % STEP, 0);
        assertLt(e, block.number);
        assertGe(e + STEP, block.number);
        assertEq(e - s, 63 * STEP);
        // Waiting a few blocks within the same grid cell gives the same window.
        vm.roll(block.number + 1);
        (uint32 s2,) = backtest.currentWindow();
        if (block.number % STEP != 1) assertEq(s2, s);
    }

    /// Attack (found in review): a curator creates a never-traded pool of the same pair, whose price
    /// never moves, to get a perfect score. The reference pool is pinned by the admin, so a proof over
    /// any other pool doesn't match the request.
    function test_untradedLookalikePoolIsRejected() public {
        (PoolKey memory dead,) = initPool(currency0, currency1, IHooks(address(0)), 100, SQRT_PRICE_1_1);
        _request();
        bytes memory out =
            _output(vaultId, address(manager), backtest.poolSlot(dead.toId()), _start(), STEP, 64, WIDTH);
        vm.prank(brevisRequest);
        vm.expectRevert(VeilVaultBacktest.NoSuchRequest.selector);
        backtest.brevisCallback(VK, out);
    }

    function test_cherryPickedOlderWindowIsRejected() public {
        _request();
        bytes memory out = _output(
            vaultId, address(manager), backtest.poolSlot(refKey.toId()), _start() - 5 * STEP, STEP, 64, WIDTH
        );
        vm.prank(brevisRequest);
        vm.expectRevert(VeilVaultBacktest.NoSuchRequest.selector);
        backtest.brevisCallback(VK, out);
    }

    function test_olderResultCannotReplaceNewer() public {
        // Request window A, then (later) window B; prove B first, then try to land A.
        _request();
        bytes memory outA = _validOutput();
        vm.roll(block.number + 10 * STEP);
        _request();
        bytes memory outB = _validOutput();
        vm.startPrank(brevisRequest);
        backtest.brevisCallback(VK, outB);
        vm.expectRevert(VeilVaultBacktest.StaleResult.selector);
        backtest.brevisCallback(VK, outA);
        vm.stopPrank();
    }

    function test_referencePoolChangedAfterRequest() public {
        _request();
        bytes memory out = _validOutput();
        (PoolKey memory newRef,) = initPool(currency0, currency1, IHooks(address(0)), 100, SQRT_PRICE_1_1);
        backtest.setReferencePool(newRef);
        vm.prank(brevisRequest);
        vm.expectRevert(VeilVaultBacktest.WrongParameters.selector);
        backtest.brevisCallback(VK, out);
    }

    function test_onlyAdminSetsReferencePool() public {
        vm.prank(curator);
        vm.expectRevert(VeilVaultBacktest.NotAdmin.selector);
        backtest.setReferencePool(refKey);
    }

    function test_referencePoolMustExist() public {
        PoolKey memory k = refKey;
        k.fee = 100;
        k.tickSpacing = 1;
        vm.expectRevert(VeilVaultBacktest.ReferencePoolNotInitialized.selector);
        backtest.setReferencePool(k);
    }

    function test_noReferencePoolForPair() public {
        (Currency a, Currency b) = deployMintAndApprove2Currencies();
        (PoolKey memory k2,) = initPool(a, b, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);
        VeilVaultHook.Mandate memory m = hook.getVault(vaultId).mandate;
        vm.prank(curator);
        uint256 v2 = hook.createVault(k2, m, -600, 600);
        vm.expectRevert(VeilVaultBacktest.NoReferencePool.selector);
        backtest.requestBacktest(v2);
    }
}
