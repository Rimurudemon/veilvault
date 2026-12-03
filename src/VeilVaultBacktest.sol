// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";

import {RLP} from "./vendor/openzeppelin/RLP.sol";
import {Memory} from "@openzeppelin/contracts/utils/Memory.sol";
import {TrieProof} from "./vendor/openzeppelin/TrieProof.sol";

import {VeilVaultHook} from "./VeilVaultHook.sol";

/// @title VeilVaultBacktest
/// @notice Stores proven "range-fit" backtests of curators' mandates.
///
/// A backtest answers, from real chain history: "over the last 64 evenly spaced sample blocks of the
/// reference pool for this token pair, how often did the price move by less than half of this vault's
/// widest allowed range between two samples, what was the biggest move and how much did it move in
/// total?" It checks whether the mandate's range width fits the pair's real volatility - the UHI11
/// theme's "backtesting" - and is not a full simulation of a strategy.
///
/// What nobody can choose:
///  - the reference pool: set per token pair by the admin (a deep, real market), not by the curator;
///  - the window: fixed by this contract from the current block on a grid of `step` blocks;
///  - the samples: all 64, at exactly start + i*step, from the pool's own Slot0, never a zero price;
///  - the width: the vault's own mandate.maxWidthTicks.
/// Anyone may request a backtest, and a result is only stored if its window is newer than the stored
/// one, so an old, calm result can't be kept in place of a newer one.
///
/// Two ways to deliver a result, both checked by the same rules (`_accept`):
///  1. On-chain history proofs (works on any chain with EIP-2935, e.g. Unichain). Anyone submits each
///     sample block's header plus `eth_getProof` account and storage proofs to `recordSamples`; the
///     contract checks the header against the chain's own block hash (EIP-2935 history contract, or
///     BLOCKHASH for the last 256 blocks), then the Merkle-Patricia proofs down to the pool's Slot0, and
///     stores the tick. `finalizeFromHistory` then computes the statistics from the 64 stored ticks.
///     Each sample must be recorded while its block hash is still available (8191 blocks for EIP-2935);
///     recorded samples are kept and shared by all vaults.
///  2. Brevis ZK coprocessor (chains where Brevis runs). The Brevis app circuit (circuit/ in this repo)
///     computes the same statistics in a ZK proof; Brevis's BrevisRequest verifies it and calls
///     `brevisCallback`. Proofs can cover history older than 8191 blocks.
///
/// Scope: same-chain only (the reference pool and this contract are on the same chain).
contract VeilVaultBacktest {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;

    /// @notice Number of price samples per backtest (must equal circuit.NumSamples).
    uint16 public constant SAMPLES = 64;
    /// @notice v4 PoolManager's `_pools` mapping slot.
    bytes32 internal constant POOLS_SLOT = bytes32(uint256(6));
    /// @notice Length of the circuit's packed output.
    uint256 internal constant OUTPUT_LENGTH = 88;
    /// @notice EIP-2935 block-hash history contract (serves the last 8191 block hashes).
    address public constant HISTORY_STORAGE = 0x0000F90827F1C53a10cb7A02335B175320002935;

    VeilVaultHook public immutable hook;
    /// @notice Brevis's BrevisRequest contract: the only caller allowed to deliver results.
    address public immutable brevisRequest;
    /// @notice Verifying-key hash of the VeilVault backtest circuit (fixed at deployment).
    bytes32 public immutable vkHash;
    /// @notice PoolManager whose storage the circuit reads (on this chain).
    IPoolManager public immutable referenceManager;
    /// @notice Blocks between samples.
    uint32 public immutable step;
    /// @notice Can set the reference pool for each token pair.
    address public admin;

    enum Source {
        None,
        Brevis,
        History
    }

    struct Result {
        Source source;
        PoolId referencePool;
        uint32 startBlock;
        uint32 endBlock;
        uint24 width; // ticks tested (the vault's mandate.maxWidthTicks)
        uint16 samples;
        uint16 inRangeCount; // out of samples - 1 steps
        uint24 maxMoveTicks; // biggest move between two consecutive samples
        uint32 sumMoveTicks; // total movement over the window
        int24 firstTick;
        int24 lastTick;
        uint64 verifiedAt;
    }

    /// @dev keccak256(vaultId, poolSlot, startBlock) => pending
    mapping(bytes32 => bool) public pending;
    /// @dev keccak256(currency0, currency1) => reference pool
    mapping(bytes32 => PoolId) public referencePoolOf;
    mapping(uint256 vaultId => Result) internal _latest;

    struct Sample {
        bool recorded;
        int24 tick;
    }

    /// @notice Proven Slot0 ticks: storage slot of a pool's Slot0 => block number => tick.
    mapping(bytes32 slot => mapping(uint256 blockNumber => Sample)) public samples;

    /// @notice One sample's proof: the block header and the PoolManager's `eth_getProof` data for the slot.
    struct SampleProof {
        uint256 blockNumber;
        bytes header; // RLP-encoded block header
        bytes[] accountProof; // eth_getProof(referenceManager, [slot], blockNumber).accountProof
        bytes[] storageProof; // eth_getProof(...).storageProof[0].proof
    }

    event ReferencePoolSet(Currency indexed currency0, Currency indexed currency1, PoolId referencePool);
    event BacktestRequested(uint256 indexed vaultId, PoolId indexed referencePool, uint32 startBlock, uint32 endBlock);
    event BacktestVerified(uint256 indexed vaultId, PoolId indexed referencePool, uint16 inRangeCount, uint16 samples);
    event SampleRecorded(bytes32 indexed slot, uint256 indexed blockNumber, int24 tick);

    error NotAdmin();
    error NoReferencePool();
    error ReferencePoolNotInitialized();
    error TooEarlyInChain();
    error NotBrevis();
    error WrongCircuit();
    error BadOutput();
    error NoSuchRequest();
    error WrongManager();
    error WrongParameters();
    error StaleResult();
    error BlockHashUnavailable(uint256 blockNumber);
    error BadHeader();
    error ZeroPrice();
    error MissingSample(uint256 index, uint256 blockNumber);

    constructor(VeilVaultHook _hook, address _brevisRequest, bytes32 _vkHash, IPoolManager _referenceManager, uint32 _step) {
        hook = _hook;
        brevisRequest = _brevisRequest;
        vkHash = _vkHash;
        referenceManager = _referenceManager;
        step = _step;
        admin = msg.sender;
    }

    // ------------------------------------------------------------------------------------------------
    // Admin: reference pools
    // ------------------------------------------------------------------------------------------------

    /// @notice Set the reference pool (a deep, real market) for a token pair.
    function setReferencePool(PoolKey calldata referenceKey) external {
        if (msg.sender != admin) revert NotAdmin();
        PoolId id = referenceKey.toId();
        (uint160 sqrtPriceX96,,,) = referenceManager.getSlot0(id);
        if (sqrtPriceX96 == 0) revert ReferencePoolNotInitialized();
        referencePoolOf[_pairKey(referenceKey.currency0, referenceKey.currency1)] = id;
        emit ReferencePoolSet(referenceKey.currency0, referenceKey.currency1, id);
    }

    function setAdmin(address newAdmin) external {
        if (msg.sender != admin) revert NotAdmin();
        admin = newAdmin;
    }

    // ------------------------------------------------------------------------------------------------
    // Request
    // ------------------------------------------------------------------------------------------------

    /// @notice The storage slot the circuit must read for a pool (its packed Slot0).
    function poolSlot(PoolId id) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(PoolId.unwrap(id), POOLS_SLOT));
    }

    function requestKey(uint256 vaultId, bytes32 slot, uint32 startBlock) public pure returns (bytes32) {
        return keccak256(abi.encode(vaultId, slot, startBlock));
    }

    /// @notice The window a backtest requested now must cover: the 64 most recent grid blocks
    ///         (multiples of `step`) strictly before the current block.
    function currentWindow() public view returns (uint32 startBlock, uint32 endBlock) {
        uint256 end = ((block.number - 1) / step) * step;
        uint256 span = uint256(SAMPLES - 1) * step;
        if (end < span) revert TooEarlyInChain();
        return (uint32(end - span), uint32(end));
    }

    /// @notice Ask for a backtest of a vault's mandate. Anyone can call this.
    function requestBacktest(uint256 vaultId) external returns (uint32 startBlock, uint32 endBlock) {
        VeilVaultHook.Vault memory v = hook.getVault(vaultId);
        PoolId refId = referencePoolOf[_pairKey(v.key.currency0, v.key.currency1)];
        if (PoolId.unwrap(refId) == bytes32(0)) revert NoReferencePool();
        (startBlock, endBlock) = currentWindow();
        pending[requestKey(vaultId, poolSlot(refId), startBlock)] = true;
        emit BacktestRequested(vaultId, refId, startBlock, endBlock);
    }

    // ------------------------------------------------------------------------------------------------
    // Brevis callback
    // ------------------------------------------------------------------------------------------------

    /// @notice Called by Brevis's BrevisRequest once the proof is verified.
    function brevisCallback(bytes32 appVkHash, bytes calldata appCircuitOutput) external {
        if (msg.sender != brevisRequest) revert NotBrevis();
        if (appVkHash != vkHash) revert WrongCircuit();
        if (appCircuitOutput.length != OUTPUT_LENGTH) revert BadOutput();
        _accept(decode(appCircuitOutput), Source.Brevis);
    }

    // ------------------------------------------------------------------------------------------------
    // On-chain history proofs (EIP-2935)
    // ------------------------------------------------------------------------------------------------

    /// @notice Verify and store Slot0 samples of a pool from chain history. Anyone can call this.
    /// @param slot The pool's Slot0 storage slot in `referenceManager` (see `poolSlot`).
    function recordSamples(bytes32 slot, SampleProof[] calldata proofs) external {
        for (uint256 i = 0; i < proofs.length; ++i) {
            SampleProof calldata p = proofs[i];
            if (samples[slot][p.blockNumber].recorded) continue;
            int24 tick = _provenTick(slot, p);
            samples[slot][p.blockNumber] = Sample({recorded: true, tick: tick});
            emit SampleRecorded(slot, p.blockNumber, tick);
        }
    }

    /// @notice Compute and store a requested backtest from the 64 recorded samples of its window.
    function finalizeFromHistory(uint256 vaultId, uint32 startBlock) external {
        VeilVaultHook.Vault memory v = hook.getVault(vaultId);
        bytes32 slot = poolSlot(referencePoolOf[_pairKey(v.key.currency0, v.key.currency1)]);

        Decoded memory d;
        d.vaultId = uint64(vaultId);
        d.poolManager = address(referenceManager);
        d.poolSlot = slot;
        d.startBlock = startBlock;
        d.step = step;
        d.samples = SAMPLES;
        d.width = v.mandate.maxWidthTicks;

        int256 prev;
        for (uint256 i = 0; i < SAMPLES; ++i) {
            uint256 b = uint256(startBlock) + i * step;
            Sample memory s = samples[slot][b];
            if (!s.recorded) revert MissingSample(i, b);
            int256 t = s.tick;
            if (i == 0) {
                d.firstTick = s.tick;
            } else {
                uint256 move = uint256(t > prev ? t - prev : prev - t);
                if (2 * move <= d.width) d.inRangeCount++;
                if (move > d.maxMoveTicks) d.maxMoveTicks = uint24(move);
                d.sumMoveTicks += uint32(move);
            }
            prev = t;
        }
        d.lastTick = int24(prev);
        _accept(d, Source.History);
    }

    /// @dev Header -> stateRoot -> PoolManager account -> storageRoot -> Slot0 word -> tick.
    function _provenTick(bytes32 slot, SampleProof calldata p) internal view returns (int24) {
        bytes32 h = _blockHash(p.blockNumber);
        if (h == bytes32(0)) revert BlockHashUnavailable(p.blockNumber);
        if (keccak256(p.header) != h) revert BadHeader();

        Memory.Slice[] memory header = RLP.decodeList(p.header);
        if (header.length < 15 || RLP.readUint256(header[8]) != p.blockNumber) revert BadHeader();
        bytes32 stateRoot = RLP.readBytes32(header[3]);

        bytes memory account = TrieProof.traverse(
            stateRoot, abi.encodePacked(keccak256(abi.encodePacked(address(referenceManager)))), p.accountProof
        );
        bytes32 storageRoot = RLP.readBytes32(RLP.decodeList(account)[2]);

        bytes memory value =
            TrieProof.traverse(storageRoot, abi.encodePacked(keccak256(abi.encodePacked(slot))), p.storageProof);
        uint256 word = RLP.decodeUint256(value);

        if (uint160(word) == 0) revert ZeroPrice();
        return int24(uint24(word >> 160));
    }

    /// @dev The chain's own hash of a past block: BLOCKHASH for the last 256 blocks, else EIP-2935.
    function _blockHash(uint256 n) internal view returns (bytes32) {
        if (n >= block.number) return bytes32(0);
        if (block.number - n <= 256) return blockhash(n);
        (bool ok, bytes memory ret) = HISTORY_STORAGE.staticcall(abi.encode(n));
        if (!ok || ret.length != 32) return bytes32(0);
        return abi.decode(ret, (bytes32));
    }

    // ------------------------------------------------------------------------------------------------
    // Shared checks (both delivery paths)
    // ------------------------------------------------------------------------------------------------

    function _accept(Decoded memory d, Source source) internal {
        bytes32 key = requestKey(d.vaultId, d.poolSlot, d.startBlock);
        if (!pending[key]) revert NoSuchRequest(); // also stops replays: the request is consumed below
        if (d.poolManager != address(referenceManager)) revert WrongManager();
        VeilVaultHook.Vault memory v = hook.getVault(d.vaultId);
        PoolId refId = referencePoolOf[_pairKey(v.key.currency0, v.key.currency1)];
        if (d.poolSlot != poolSlot(refId)) revert WrongParameters(); // reference pool changed since
        if (d.step != step || d.samples != SAMPLES || d.width != v.mandate.maxWidthTicks) revert WrongParameters();
        if (d.startBlock <= _latest[d.vaultId].startBlock && _latest[d.vaultId].verifiedAt != 0) {
            revert StaleResult();
        }
        delete pending[key];

        _latest[d.vaultId] = Result({
            source: source,
            referencePool: refId,
            startBlock: d.startBlock,
            endBlock: d.startBlock + (SAMPLES - 1) * step,
            width: d.width,
            samples: d.samples,
            inRangeCount: d.inRangeCount,
            maxMoveTicks: d.maxMoveTicks,
            sumMoveTicks: d.sumMoveTicks,
            firstTick: d.firstTick,
            lastTick: d.lastTick,
            verifiedAt: uint64(block.timestamp)
        });
        emit BacktestVerified(d.vaultId, refId, d.inRangeCount, d.samples);
    }

    function _pairKey(Currency c0, Currency c1) internal pure returns (bytes32) {
        return keccak256(abi.encode(c0, c1));
    }

    // ------------------------------------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------------------------------------

    function latest(uint256 vaultId) external view returns (Result memory) {
        return _latest[vaultId];
    }

    /// @notice Share of steps the range stayed in, in basis points (0 if no backtest yet).
    function inRangeBps(uint256 vaultId) external view returns (uint256) {
        Result memory r = _latest[vaultId];
        if (r.samples < 2) return 0;
        return uint256(r.inRangeCount) * 10_000 / (r.samples - 1);
    }

    // ------------------------------------------------------------------------------------------------
    // Output decoding (layout fixed by circuit/backtest.go: abi.encodePacked, 88 bytes)
    // ------------------------------------------------------------------------------------------------

    struct Decoded {
        uint64 vaultId;
        address poolManager;
        bytes32 poolSlot;
        uint32 startBlock;
        uint32 step;
        uint16 samples;
        uint24 width;
        uint16 inRangeCount;
        uint24 maxMoveTicks;
        uint32 sumMoveTicks;
        int24 firstTick;
        int24 lastTick;
    }

    function decode(bytes calldata o) public pure returns (Decoded memory d) {
        if (o.length != OUTPUT_LENGTH) revert BadOutput();
        d.vaultId = uint64(bytes8(o[0:8]));
        d.poolManager = address(bytes20(o[8:28]));
        d.poolSlot = bytes32(o[28:60]);
        d.startBlock = uint32(bytes4(o[60:64]));
        d.step = uint32(bytes4(o[64:68]));
        d.samples = uint16(bytes2(o[68:70]));
        d.width = uint24(bytes3(o[70:73]));
        d.inRangeCount = uint16(bytes2(o[73:75]));
        d.maxMoveTicks = uint24(bytes3(o[75:78]));
        d.sumMoveTicks = uint32(bytes4(o[78:82]));
        d.firstTick = _fromOffset(uint24(bytes3(o[82:85])));
        d.lastTick = _fromOffset(uint24(bytes3(o[85:88])));
    }

    /// @dev The circuit outputs ticks in offset-binary (tick + 2^23).
    function _fromOffset(uint24 x) internal pure returns (int24) {
        return int24(int256(uint256(x)) - int256(1 << 23));
    }
}
