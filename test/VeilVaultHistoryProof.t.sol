// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test, console2} from "forge-std/Test.sol";
import {stdJson} from "forge-std/StdJson.sol";
import {Deployers} from "v4-core-test/utils/Deployers.sol";

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";

import {VeilVaultHook} from "../src/VeilVaultHook.sol";
import {VeilVaultBacktest} from "../src/VeilVaultBacktest.sol";
import {TrieProof} from "../src/vendor/openzeppelin/TrieProof.sol";
import {RLP} from "../src/vendor/openzeppelin/RLP.sol";

/// Real proofs from Unichain Sepolia (test/fixtures/history_samples.json, made by script/fetch_samples.sh):
/// the deployed reference pool's Slot0 in Uniswap's PoolManager at 5 blocks 300 apart. The first two are
/// from before the pool was created (the node returned proofs that the slot is absent); the last three
/// hold its real price. Block hashes in the fixture come from the RPC, independently of the headers.
contract VeilVaultHistoryProofTest is Test {
    using stdJson for string;

    IPoolManager constant UNICHAIN_SEPOLIA_PM = IPoolManager(0x00B036B58a818B1BC34d502D3fE730Db729e62AC);
    address constant HISTORY = 0x0000F90827F1C53a10cb7A02335B175320002935;

    VeilVaultBacktest backtest;
    string fixture;
    bytes32 slot;

    function setUp() public {
        fixture = vm.readFile("test/fixtures/history_samples.json");
        slot = fixture.readBytes32(".slot");
        // Only recordSamples is exercised here, which needs nothing but the reference manager's address.
        backtest = new VeilVaultBacktest(VeilVaultHook(address(0)), address(0), bytes32(0), UNICHAIN_SEPOLIA_PM, 300);
        vm.roll(69_221_100 + 5_000); // all fixture blocks are > 256 blocks old: EIP-2935 path
    }

    function _proof(uint256 i) internal view returns (VeilVaultBacktest.SampleProof memory p) {
        string memory k = string.concat(".samples[", vm.toString(i), "]");
        p.blockNumber = fixture.readUint(string.concat(k, ".blockNumber"));
        p.header = fixture.readBytes(string.concat(k, ".header"));
        p.accountProof = fixture.readBytesArray(string.concat(k, ".accountProof"));
        p.storageProof = fixture.readBytesArray(string.concat(k, ".storageProof"));
    }

    function _hash(uint256 i) internal view returns (bytes32) {
        return fixture.readBytes32(string.concat(".samples[", vm.toString(i), "].hash"));
    }

    /// The tick in the value the RPC reported (eth_getProof's storageProof[0].value).
    function _rpcTick(uint256 i) internal view returns (int24) {
        uint256 v = fixture.readUint(string.concat(".samples[", vm.toString(i), "].value"));
        return int24(uint24(v >> 160));
    }

    /// Serve the chain's real block hashes from the EIP-2935 address (forge doesn't run the system call).
    function _mockHistory(uint256 i) internal {
        vm.mockCall(HISTORY, abi.encode(_proof(i).blockNumber), abi.encode(_hash(i)));
    }

    /// A node whose hash doesn't match its parent's reference: what any changed node, key or root causes.
    bytes internal BAD_NODE =
        abi.encodeWithSelector(TrieProof.TrieProofTraversalError.selector, TrieProof.ProofError.INVALID_LARGE_NODE);

    function _one(uint256 i) internal view returns (VeilVaultBacktest.SampleProof[] memory ps) {
        ps = new VeilVaultBacktest.SampleProof[](1);
        ps[0] = _proof(i);
    }

    function test_recordsRealSamples() public {
        VeilVaultBacktest.SampleProof[] memory ps = new VeilVaultBacktest.SampleProof[](3);
        for (uint256 i = 0; i < 3; i++) {
            _mockHistory(i + 2);
            ps[i] = _proof(i + 2);
        }
        uint256 g = gasleft();
        backtest.recordSamples(slot, ps);
        console2.log("gas per sample", (g - gasleft()) / 3);
        for (uint256 i = 0; i < 3; i++) {
            (bool recorded, int24 tick) = backtest.samples(slot, ps[i].blockNumber);
            assertTrue(recorded);
            assertEq(tick, _rpcTick(i + 2), "tick differs from the RPC's value");
        }
    }

    function test_recentBlockUsesBlockhash() public {
        VeilVaultBacktest.SampleProof memory p = _proof(3);
        vm.roll(p.blockNumber + 10);
        vm.setBlockhash(p.blockNumber, _hash(3)); // no EIP-2935 mock: BLOCKHASH path
        backtest.recordSamples(slot, _one(3));
        (bool recorded,) = backtest.samples(slot, p.blockNumber);
        assertTrue(recorded);
    }

    function test_recordingTwiceIsHarmless() public {
        _mockHistory(2);
        backtest.recordSamples(slot, _one(2));
        backtest.recordSamples(slot, _one(2));
    }

    /// Before the pool existed its slot is absent: the proof is an exclusion proof and must not read as 0.
    function test_absentSlotRejected() public {
        _mockHistory(0);
        vm.expectRevert(RLP.RLPInvalidEncoding.selector);
        backtest.recordSamples(slot, _one(0));
    }

    function test_unavailableBlockHashRejected() public {
        uint256 b = _proof(2).blockNumber; // no mock: the history contract has no code here
        vm.expectRevert(abi.encodeWithSelector(VeilVaultBacktest.BlockHashUnavailable.selector, b));
        backtest.recordSamples(slot, _one(2));
    }

    function test_futureBlockRejected() public {
        vm.roll(_proof(2).blockNumber);
        vm.expectRevert(abi.encodeWithSelector(VeilVaultBacktest.BlockHashUnavailable.selector, _proof(2).blockNumber));
        backtest.recordSamples(slot, _one(2));
    }

    function test_headerOfAnotherBlockRejected() public {
        vm.mockCall(HISTORY, abi.encode(_proof(2).blockNumber), abi.encode(_hash(3)));
        vm.expectRevert(VeilVaultBacktest.BadHeader.selector);
        backtest.recordSamples(slot, _one(2));
    }

    /// The header must hash to the block hash AND carry that block number.
    function test_headerRelabelledAsOtherBlockRejected() public {
        VeilVaultBacktest.SampleProof[] memory ps = _one(2);
        ps[0].blockNumber = _proof(3).blockNumber; // header of block 2, claimed for block 3's number
        vm.mockCall(HISTORY, abi.encode(ps[0].blockNumber), abi.encode(_hash(2)));
        vm.expectRevert(VeilVaultBacktest.BadHeader.selector);
        backtest.recordSamples(slot, ps);
    }

    function test_tamperedStorageProofRejected() public {
        _mockHistory(2);
        VeilVaultBacktest.SampleProof[] memory ps = _one(2);
        bytes memory last = ps[0].storageProof[ps[0].storageProof.length - 1];
        last[last.length - 1] ^= 0x01; // change the stored word's last byte
        vm.expectRevert(BAD_NODE);
        backtest.recordSamples(slot, ps);
    }

    function test_tamperedAccountProofRejected() public {
        _mockHistory(2);
        VeilVaultBacktest.SampleProof[] memory ps = _one(2);
        ps[0].accountProof[3][40] ^= 0x01;
        vm.expectRevert(BAD_NODE);
        backtest.recordSamples(slot, ps);
    }

    function test_proofClaimedForAnotherSlotRejected() public {
        _mockHistory(2);
        vm.expectRevert(BAD_NODE);
        backtest.recordSamples(keccak256("another pool's slot"), _one(2));
    }

    function test_proofForAnotherManagerRejected() public {
        VeilVaultBacktest other =
            new VeilVaultBacktest(VeilVaultHook(address(0)), address(0), bytes32(0), IPoolManager(address(0xBEEF)), 300);
        _mockHistory(2);
        vm.expectRevert(BAD_NODE);
        other.recordSamples(slot, _one(2));
    }
}

/// Lets the finalize tests store ticks directly (the proof path is tested above).
contract VeilVaultBacktestHarness is VeilVaultBacktest {
    constructor(VeilVaultHook h, IPoolManager m, uint32 s) VeilVaultBacktest(h, address(0), bytes32(0), m, s) {}

    function setSample(bytes32 slot, uint256 blockNumber, int24 tick) external {
        samples[slot][blockNumber] = Sample({recorded: true, tick: tick});
    }
}

contract VeilVaultHistoryFinalizeTest is Test, Deployers {
    using stdJson for string;
    using PoolIdLibrary for PoolKey;

    VeilVaultHook hook;
    VeilVaultBacktestHarness backtest;
    PoolKey refKey;
    uint256 vaultId;
    bytes32 slot;
    uint32 constant STEP = 300;

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();
        address flags = address(uint160(Hooks.BEFORE_ADD_LIQUIDITY_FLAG | Hooks.BEFORE_SWAP_FLAG) ^ (0x7777 << 144));
        deployCodeTo("VeilVaultHook.sol:VeilVaultHook", abi.encode(manager), flags);
        hook = VeilVaultHook(flags);
        (key,) = initPool(currency0, currency1, IHooks(address(hook)), 3000, SQRT_PRICE_1_1);
        (refKey,) = initPool(currency0, currency1, IHooks(address(0)), 500, SQRT_PRICE_1_1);

        VeilVaultHook.Mandate memory m;
        m.maxWidthTicks = 1200;
        m.maxCenterDistanceTicks = 600;
        m.maxBandWidthTicks = 120;
        m.maxBlockDeviationTicks = 30;
        m.minCommitDelay = 1 hours;
        m.executionWindow = 1 days;
        m.minMoveInterval = 1 hours;
        vaultId = hook.createVault(key, m, -600, 600);

        backtest = new VeilVaultBacktestHarness(hook, manager, STEP);
        backtest.setReferencePool(refKey);
        slot = backtest.poolSlot(refKey.toId());
        vm.roll(1_000_000);
    }

    /// Same tick path as circuit.DemoTicks() in Go.
    function _demoTicks() internal pure returns (int24[64] memory t) {
        int24[12] memory pattern = [int24(12), -40, 85, -7, 300, -260, 33, -1, 0, 950, -1200, 45];
        int24 x = -200_311;
        for (uint256 i = 0; i < 64; i++) {
            t[i] = x;
            x += pattern[i % 12];
        }
    }

    function _requestAndFill(int24[64] memory ticks) internal returns (uint32 start) {
        (start,) = backtest.requestBacktest(vaultId);
        for (uint256 i = 0; i < 64; i++) {
            backtest.setSample(slot, uint256(start) + i * STEP, ticks[i]);
        }
    }

    /// The on-chain history path computes exactly what the Brevis circuit computes for the same 64 ticks
    /// (numbers from test/fixtures/backtest_output.json, generated by the Go circuit tests).
    function test_historyPathMatchesCircuit() public {
        uint32 start = _requestAndFill(_demoTicks());
        backtest.finalizeFromHistory(vaultId, start);

        string memory f = vm.readFile("test/fixtures/backtest_output.json");
        VeilVaultBacktest.Result memory r = backtest.latest(vaultId);
        assertEq(uint8(r.source), uint8(VeilVaultBacktest.Source.History));
        assertEq(r.width, f.readUint(".width"));
        assertEq(r.inRangeCount, f.readUint(".inRange"));
        assertEq(r.maxMoveTicks, f.readUint(".maxMove"));
        assertEq(r.sumMoveTicks, f.readUint(".sumMove"));
        assertEq(int256(r.firstTick), f.readInt(".firstTick"));
        assertEq(int256(r.lastTick), f.readInt(".lastTick"));
        assertEq(r.startBlock, start);
        assertEq(r.endBlock, start + 63 * STEP);
        assertEq(r.samples, 64);
    }

    function test_missingSampleRejected() public {
        int24[64] memory t = _demoTicks();
        (uint32 start,) = backtest.requestBacktest(vaultId);
        for (uint256 i = 0; i < 64; i++) {
            if (i != 40) backtest.setSample(slot, uint256(start) + i * STEP, t[i]);
        }
        vm.expectRevert(abi.encodeWithSelector(VeilVaultBacktest.MissingSample.selector, 40, uint256(start) + 40 * STEP));
        backtest.finalizeFromHistory(vaultId, start);
    }

    function test_unrequestedWindowRejected() public {
        (uint32 start,) = backtest.currentWindow();
        for (uint256 i = 0; i < 64; i++) {
            backtest.setSample(slot, uint256(start) + i * STEP, 0);
        }
        vm.expectRevert(VeilVaultBacktest.NoSuchRequest.selector);
        backtest.finalizeFromHistory(vaultId, start);
    }

    function test_finalizeConsumesRequest() public {
        uint32 start = _requestAndFill(_demoTicks());
        backtest.finalizeFromHistory(vaultId, start);
        vm.expectRevert(VeilVaultBacktest.NoSuchRequest.selector);
        backtest.finalizeFromHistory(vaultId, start);
    }

    /// Samples of another pool (e.g. an untraded lookalike) don't count for this vault's window.
    function test_otherPoolsSamplesIgnored() public {
        (uint32 start,) = backtest.requestBacktest(vaultId);
        bytes32 otherSlot = keccak256("lookalike pool");
        for (uint256 i = 0; i < 64; i++) {
            backtest.setSample(otherSlot, uint256(start) + i * STEP, 0);
        }
        vm.expectRevert(abi.encodeWithSelector(VeilVaultBacktest.MissingSample.selector, 0, uint256(start)));
        backtest.finalizeFromHistory(vaultId, start);
    }

    function test_olderWindowCannotReplaceNewer() public {
        (uint32 oldStart,) = backtest.requestBacktest(vaultId);
        vm.roll(block.number + 10 * STEP);
        uint32 newStart = _requestAndFill(_demoTicks());
        backtest.finalizeFromHistory(vaultId, newStart);
        int24[64] memory t = _demoTicks();
        for (uint256 i = 0; i < 64; i++) {
            backtest.setSample(slot, uint256(oldStart) + i * STEP, t[i]);
        }
        vm.expectRevert(VeilVaultBacktest.StaleResult.selector);
        backtest.finalizeFromHistory(vaultId, oldStart);
    }
}
