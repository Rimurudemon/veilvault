// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {BaseHook} from "@openzeppelin/uniswap-hooks/base/BaseHook.sol";
import {CurrencySettler} from "@openzeppelin/uniswap-hooks/utils/CurrencySettler.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "@uniswap/v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";
import {TickMath} from "@uniswap/v4-core/src/libraries/TickMath.sol";
import {FullMath} from "@uniswap/v4-core/src/libraries/FullMath.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LiquidityAmounts} from "@uniswap/v4-periphery/src/libraries/LiquidityAmounts.sol";

import {VaultMath} from "./libraries/VaultMath.sol";

/// @title VeilVaultHook
/// @notice A Uniswap v4 hook that runs curator-managed LP vaults whose rebalancing plans stay hidden
///         until the moment they execute.
///
/// How it works, in short:
///  1. A curator creates a vault on a pool that uses this hook, with a public *mandate* (the LPs' rules).
///  2. LPs deposit both tokens and receive vault shares. The hook owns one Uniswap position per vault.
///  3. To move the range, the curator first *commits* only a hash (fingerprint) of the plan.
///  4. After a minimum wait, and before a deadline, anyone holding the plan reveals it; the hook checks
///     the hash, the mandate and the committed price-safety band, then moves the liquidity in the same
///     transaction.
///  5. Every commitment ends as Executed or Expired and stays on the record. Each commitment opens a
///     scoring period that closes at the curator's next commitment: the vault's value per share is
///     compared with simply holding the tokens it had at the commit (the public track record).
///  6. The performance fee uses a separate "just hold" basket that only resets when a fee is charged,
///     so a losing stretch can't be wiped by committing again. The fee is paid only on value above
///     both that basket and the high-water mark, at most once per `feePeriod`.
///
/// Deposits are pro rata: a new LP pays for exactly their slice of the current position and of the
/// idle tokens, so a deposit never moves the existing LPs' tokens (and can't be used to make the vault
/// trade at a manipulated price).
///
/// Hook callbacks:
///  - beforeAddLiquidity: blocks anyone except the hook from adding liquidity (v4 skips callbacks for the
///    hook's own calls), so all liquidity in VeilVault pools is vault liquidity.
///  - beforeSwap: records the pool tick at the first swap of each block, used to reject a plan when the
///    price has been pushed within the same block (in-block manipulation guard).
contract VeilVaultHook is BaseHook, IUnlockCallback, ReentrancyGuardTransient {
    using PoolIdLibrary for PoolKey;
    using StateLibrary for IPoolManager;
    using CurrencySettler for Currency;
    using SafeERC20 for IERC20;

    // ------------------------------------------------------------------------------------------------
    // Types
    // ------------------------------------------------------------------------------------------------

    /// @notice The LPs' rules for a vault. Fixed at creation and public.
    struct Mandate {
        uint24 maxWidthTicks; // widest range the curator may choose (tickUpper - tickLower)
        uint24 maxCenterDistanceTicks; // how far the range's middle may sit from the current tick
        uint24 maxBandWidthTicks; // widest price-safety band a plan may commit to
        uint24 maxBlockDeviationTicks; // max move of the price within the execution block
        uint32 minCommitDelay; // seconds between commit and the earliest reveal
        uint32 executionWindow; // seconds after the earliest reveal before the plan expires
        uint32 minMoveInterval; // seconds between two executed moves
        uint16 performanceFeeBps; // share of outperformance paid to the curator (max 50%)
        uint32 feePeriod; // minimum seconds between two performance-fee charges
    }

    /// @notice The public parts of a plan, revealed at execution.
    struct Plan {
        int24 tickLower; // new range, lower tick
        int24 tickUpper; // new range, upper tick
        int24 bandLowerTick; // price-safety band: the plan only runs if the current tick is inside it
        int24 bandUpperTick;
    }

    enum Status {
        None,
        Committed,
        Executed,
        Expired
    }

    /// @notice One commitment and its outcome: the curator's public track record.
    struct Record {
        bytes32 commitHash;
        Status status;
        uint64 committedAt;
        uint64 executedAt;
        int24 tickAtCommit;
        int24 tickAtExecution;
        int24 tickLower; // revealed range (0 until executed)
        int24 tickUpper;
        // Snapshot taken at commit time, so the decision is scored from the moment it was made.
        uint256 navPerShareAtCommit; // vault value per share, token1 units (1e18 scale)
        uint256 hold0PerShare; // tokens per share at commit (the "just hold" benchmark)
        uint256 hold1PerShare;
        // Filled in at the curator's next commit: how the vault did over [this commit, next commit).
        bool scored;
        uint256 navPerShareAtClose;
        uint256 holdPerShareAtClose; // value of the held tokens at close
        uint256 feeShares; // performance-fee shares minted to the curator
    }

    struct Vault {
        PoolKey key;
        address curator;
        Mandate mandate;
        int24 tickLower; // current position range
        int24 tickUpper;
        uint128 liquidity; // current position liquidity (owned by this hook, salt = vaultId)
        uint256 idle0; // tokens held by the hook for this vault, not in the position
        uint256 idle1;
        uint256 totalShares;
        uint256 highWaterMark; // value per share right after the last fee (1e18 scale, token1 units)
        // Fee benchmark: tokens per share at the first deposit / the last fee charge (1e18 scale).
        uint256 feeHold0PerShare;
        uint256 feeHold1PerShare;
        uint64 lastFeeAt;
        uint64 lastExecutedAt;
        uint32 planCount; // number of commitments ever made (records[0..planCount-1])
        uint32 executedCount;
        uint32 expiredCount;
    }

    /// @dev Last-seen block and the tick at the first swap of that block, per pool.
    struct BlockTick {
        uint64 blockNumber;
        int24 tick;
    }

    enum Action {
        Sync, // collect fees and (re)deploy idle tokens into the current range
        Withdraw, // collect fees, remove a fraction of the liquidity
        Rebalance, // collect fees, remove everything, add into the new range
        AddFrom // collect fees, add liquidity paid for directly by a depositor
    }

    // ------------------------------------------------------------------------------------------------
    // Constants & storage
    // ------------------------------------------------------------------------------------------------

    /// @notice Shares locked forever on the first deposit (protects against share-price inflation).
    uint256 public constant MIN_SHARES = 1000;
    uint16 public constant MAX_PERFORMANCE_FEE_BPS = 5000;
    /// @dev Wei kept back when deploying idle tokens, so pool rounding can never overdraw a vault.
    uint256 internal constant DEPLOY_DUST = 2;

    uint256 public vaultCount;
    mapping(uint256 vaultId => Vault) internal _vaults;
    mapping(uint256 vaultId => mapping(uint256 planId => Record)) internal _records;
    mapping(uint256 vaultId => mapping(address lp => uint256)) public sharesOf;
    mapping(PoolId => BlockTick) public blockStartTick;

    // ------------------------------------------------------------------------------------------------
    // Events & errors
    // ------------------------------------------------------------------------------------------------

    event VaultCreated(
        uint256 indexed vaultId, PoolId indexed poolId, address indexed curator, Mandate mandate, int24 tickLower, int24 tickUpper
    );
    event Deposited(uint256 indexed vaultId, address indexed lp, uint256 shares, uint256 amount0, uint256 amount1);
    event Withdrawn(uint256 indexed vaultId, address indexed lp, uint256 shares, uint256 amount0, uint256 amount1);
    event Migrated(uint256 indexed fromVault, uint256 indexed toVault, address indexed lp, uint256 sharesIn, uint256 sharesOut);
    event PlanCommitted(uint256 indexed vaultId, uint256 indexed planId, bytes32 commitHash, int24 tickAtCommit);
    event PlanExecuted(uint256 indexed vaultId, uint256 indexed planId, int24 tickLower, int24 tickUpper, int24 tickAtExecution);
    event PlanExpired(uint256 indexed vaultId, uint256 indexed planId);
    event PlanScored(
        uint256 indexed vaultId,
        uint256 indexed planId,
        uint256 navPerShareAtCommit,
        uint256 navPerShareAtClose,
        uint256 holdPerShareAtClose,
        uint256 feeShares
    );

    error LiquidityOnlyViaVault();
    error PoolNotUsingThisHook();
    error PoolNotInitialized();
    error NativeCurrencyUnsupported();
    error BadMandate();
    error BadRange();
    error UnknownVault();
    error NotCurator();
    error PlanPending();
    error NoPendingPlan();
    error TooEarly();
    error TooLate();
    error NotExpiredYet();
    error HashMismatch();
    error RangeTooWide();
    error RangeTooFarFromPrice();
    error BandTooWide();
    error PriceOutsideBand();
    error PriceMovedInBlock();
    error ZeroShares();
    error InsufficientShares();
    error Slippage();
    error CurrencyMismatch();

    // ------------------------------------------------------------------------------------------------
    // Setup
    // ------------------------------------------------------------------------------------------------

    constructor(IPoolManager _poolManager) BaseHook(_poolManager) {}

    function getHookPermissions() public pure override returns (Hooks.Permissions memory p) {
        p.beforeAddLiquidity = true;
        p.beforeSwap = true;
    }

    // ------------------------------------------------------------------------------------------------
    // Hook callbacks
    // ------------------------------------------------------------------------------------------------

    /// @dev Only reached for outside callers: v4 does not call a hook for its own modifyLiquidity calls.
    function _beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        internal
        pure
        override
        returns (bytes4)
    {
        revert LiquidityOnlyViaVault();
    }

    /// @dev Remember the tick before the first swap of each block.
    function _beforeSwap(address, PoolKey calldata key, SwapParams calldata, bytes calldata)
        internal
        override
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        PoolId id = key.toId();
        BlockTick storage bt = blockStartTick[id];
        if (bt.blockNumber != block.number) {
            (, int24 tick,,) = poolManager.getSlot0(id);
            bt.blockNumber = uint64(block.number);
            bt.tick = tick;
        }
        return (this.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, 0);
    }

    // ------------------------------------------------------------------------------------------------
    // Vault lifecycle
    // ------------------------------------------------------------------------------------------------

    /// @notice Create a curator vault on an initialised pool that uses this hook.
    /// @param tickLower Starting range (public: there is no liquidity to front-run yet).
    function createVault(PoolKey calldata key, Mandate calldata mandate, int24 tickLower, int24 tickUpper)
        external
        returns (uint256 vaultId)
    {
        if (address(key.hooks) != address(this)) revert PoolNotUsingThisHook();
        if (key.currency0.isAddressZero()) revert NativeCurrencyUnsupported();
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(key.toId());
        if (sqrtPriceX96 == 0) revert PoolNotInitialized();
        if (
            mandate.maxWidthTicks == 0 || mandate.maxBandWidthTicks == 0 || mandate.executionWindow == 0
                || mandate.performanceFeeBps > MAX_PERFORMANCE_FEE_BPS
        ) revert BadMandate();
        _checkRangeShape(key, tickLower, tickUpper);
        if (uint256(int256(tickUpper) - int256(tickLower)) > mandate.maxWidthTicks) revert RangeTooWide();

        vaultId = vaultCount++;
        Vault storage v = _vaults[vaultId];
        v.key = key;
        v.curator = msg.sender;
        v.mandate = mandate;
        v.tickLower = tickLower;
        v.tickUpper = tickUpper;
        emit VaultCreated(vaultId, key.toId(), msg.sender, mandate, tickLower, tickUpper);
    }

    /// @notice Deposit both tokens in the vault's current proportions and receive shares.
    /// @param amount0Max Most token0 the caller is willing to pay.
    /// @param amount1Max Most token1 the caller is willing to pay.
    /// @param minShares Revert if fewer shares would be minted.
    function deposit(uint256 vaultId, uint256 amount0Max, uint256 amount1Max, uint256 minShares)
        external
        nonReentrant
        returns (uint256 shares, uint256 amount0, uint256 amount1)
    {
        Vault storage v = _vault(vaultId);
        _sync(vaultId, false); // collect fees so the vault's totals are current
        (shares, amount0, amount1) = _depositFrom(v, vaultId, msg.sender, msg.sender, amount0Max, amount1Max);
        if (shares == 0 || shares < minShares) revert Slippage();
        emit Deposited(vaultId, msg.sender, shares, amount0, amount1);
    }

    /// @notice Burn shares and receive the matching slice of the vault's tokens.
    function withdraw(uint256 vaultId, uint256 shares, uint256 amount0Min, uint256 amount1Min)
        external
        nonReentrant
        returns (uint256 amount0, uint256 amount1)
    {
        Vault storage v = _vault(vaultId);
        (amount0, amount1) = _withdrawInternal(v, vaultId, msg.sender, shares);
        if (amount0 < amount0Min || amount1 < amount1Min) revert Slippage();
        _push(v.key.currency0, msg.sender, amount0);
        _push(v.key.currency1, msg.sender, amount1);
        emit Withdrawn(vaultId, msg.sender, shares, amount0, amount1);
    }

    /// @notice Move shares from one curator's vault to another's in one step (same token pair).
    /// @dev Tokens that don't fit the destination vault's proportions are returned to the caller.
    function migrate(uint256 fromVault, uint256 toVault, uint256 shares, uint256 minSharesOut)
        external
        nonReentrant
        returns (uint256 sharesOut)
    {
        Vault storage src = _vault(fromVault);
        Vault storage dst = _vault(toVault);
        if (
            Currency.unwrap(src.key.currency0) != Currency.unwrap(dst.key.currency0)
                || Currency.unwrap(src.key.currency1) != Currency.unwrap(dst.key.currency1)
        ) revert CurrencyMismatch();

        (uint256 out0, uint256 out1) = _withdrawInternal(src, fromVault, msg.sender, shares);

        _sync(toVault, false);
        // The withdrawn tokens are already in the hook, so the hook itself pays for the new shares.
        uint256 used0;
        uint256 used1;
        (sharesOut, used0, used1) = _depositFrom(dst, toVault, address(this), msg.sender, out0, out1);
        if (sharesOut == 0 || sharesOut < minSharesOut) revert Slippage();

        _push(src.key.currency0, msg.sender, out0 - used0);
        _push(src.key.currency1, msg.sender, out1 - used1);
        emit Migrated(fromVault, toVault, msg.sender, shares, sharesOut);
    }

    // ------------------------------------------------------------------------------------------------
    // Commit -> reveal & execute
    // ------------------------------------------------------------------------------------------------

    /// @notice The fingerprint a curator commits to. Compute it off-chain; never send the plan itself.
    /// @dev Binds the plan to this chain, this hook, this vault and this plan number, so a commitment
    ///      can't be replayed elsewhere. `salt` must be secret and random, or the plan could be guessed.
    function planHash(uint256 vaultId, uint256 planId, Plan calldata plan, bytes32 salt)
        public
        view
        returns (bytes32)
    {
        return keccak256(abi.encode(block.chainid, address(this), vaultId, planId, plan, salt));
    }

    /// @notice Curator commits to a hidden plan. Everyone sees that a plan exists and when; not what it is.
    function commit(uint256 vaultId, bytes32 commitHash) external nonReentrant returns (uint256 planId) {
        Vault storage v = _vault(vaultId);
        if (msg.sender != v.curator) revert NotCurator();
        if (v.planCount > 0 && _records[vaultId][v.planCount - 1].status == Status.Committed) revert PlanPending();

        _sync(vaultId, false); // fees in, so the snapshot is accurate

        (uint160 sqrtPriceX96, int24 tick,,) = poolManager.getSlot0(v.key.toId());
        // Values are read at the spot price, so refuse if the price was pushed within this block.
        _checkBlockDeviation(v, tick);

        // Close the previous period: score it and charge any performance fee (mints shares).
        if (v.planCount > 0) _score(v, vaultId, v.planCount - 1, sqrtPriceX96);

        (uint256 total0, uint256 total1) = _totals(v, sqrtPriceX96);
        planId = v.planCount++;
        Record storage r = _records[vaultId][planId];
        r.commitHash = commitHash;
        r.status = Status.Committed;
        r.committedAt = uint64(block.timestamp);
        r.tickAtCommit = tick;
        r.hold0PerShare = VaultMath.perShare(total0, v.totalShares);
        r.hold1PerShare = VaultMath.perShare(total1, v.totalShares);
        r.navPerShareAtCommit = VaultMath.perShare(VaultMath.valueInToken1(total0, total1, sqrtPriceX96), v.totalShares);

        emit PlanCommitted(vaultId, planId, commitHash, tick);
    }

    /// @notice Reveal the pending plan and execute it in the same transaction.
    /// @dev Callable by anyone who knows the plan and salt (e.g. a private relayer acting for the curator).
    function reveal(uint256 vaultId, Plan calldata plan, bytes32 salt) external nonReentrant {
        Vault storage v = _vault(vaultId);
        if (v.planCount == 0) revert NoPendingPlan();
        uint256 planId = v.planCount - 1;
        Record storage r = _records[vaultId][planId];
        if (r.status != Status.Committed) revert NoPendingPlan();

        // 1. Timing.
        Mandate memory m = v.mandate;
        uint256 earliest = uint256(r.committedAt) + m.minCommitDelay;
        if (block.timestamp < earliest) revert TooEarly();
        if (block.timestamp > earliest + m.executionWindow) revert TooLate();
        if (v.lastExecutedAt != 0 && block.timestamp < uint256(v.lastExecutedAt) + m.minMoveInterval) revert TooEarly();

        // 2. The plan is the one that was committed.
        if (planHash(vaultId, planId, plan, salt) != r.commitHash) revert HashMismatch();

        // 3. The plan obeys the mandate, and the price is where the curator said it would be.
        (, int24 tick,,) = poolManager.getSlot0(v.key.toId());
        _checkPlan(v, plan, tick);

        // 4. Move the liquidity (the callback collects fees first).
        poolManager.unlock(
            abi.encode(Action.Rebalance, vaultId, uint256(0), plan.tickLower, plan.tickUpper, address(0))
        );

        r.status = Status.Executed;
        r.executedAt = uint64(block.timestamp);
        r.tickAtExecution = tick;
        r.tickLower = plan.tickLower;
        r.tickUpper = plan.tickUpper;
        v.lastExecutedAt = uint64(block.timestamp);
        v.executedCount++;

        emit PlanExecuted(vaultId, planId, plan.tickLower, plan.tickUpper, tick);
    }

    /// @notice Mark a pending plan as expired once its window has passed. Anyone can call this.
    ///         Expired plans stay on the record and count against the curator.
    function expire(uint256 vaultId) external {
        Vault storage v = _vault(vaultId);
        if (v.planCount == 0) revert NoPendingPlan();
        uint256 planId = v.planCount - 1;
        Record storage r = _records[vaultId][planId];
        if (r.status != Status.Committed) revert NoPendingPlan();
        // The curator may give up early (it still counts as expired); anyone else must wait.
        if (msg.sender != v.curator) {
            uint256 deadline = uint256(r.committedAt) + v.mandate.minCommitDelay + v.mandate.executionWindow;
            if (block.timestamp <= deadline) revert NotExpiredYet();
        }
        r.status = Status.Expired;
        v.expiredCount++;
        emit PlanExpired(vaultId, planId);
    }

    // ------------------------------------------------------------------------------------------------
    // Views
    // ------------------------------------------------------------------------------------------------

    function getVault(uint256 vaultId) external view returns (Vault memory) {
        return _vaults[vaultId];
    }

    function getRecord(uint256 vaultId, uint256 planId) external view returns (Record memory) {
        return _records[vaultId][planId];
    }

    /// @notice Current token totals of a vault (position at the current price + idle). Excludes fees not
    ///         yet collected; those are collected on every deposit, withdrawal, commit and reveal.
    function vaultTotals(uint256 vaultId) external view returns (uint256 total0, uint256 total1) {
        Vault storage v = _vaults[vaultId];
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(v.key.toId());
        return _totals(v, sqrtPriceX96);
    }

    /// @notice Current value per share in token1 units (1e18 scale).
    function navPerShare(uint256 vaultId) external view returns (uint256) {
        Vault storage v = _vaults[vaultId];
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(v.key.toId());
        (uint256 t0, uint256 t1) = _totals(v, sqrtPriceX96);
        return VaultMath.perShare(VaultMath.valueInToken1(t0, t1, sqrtPriceX96), v.totalShares);
    }

    // ------------------------------------------------------------------------------------------------
    // PoolManager interaction
    // ------------------------------------------------------------------------------------------------

    /// @dev Single entry point for all liquidity changes. Runs inside PoolManager.unlock.
    function unlockCallback(bytes calldata data) external onlyPoolManager returns (bytes memory) {
        (Action action, uint256 vaultId, uint256 arg, int24 newLower, int24 newUpper, address payer) =
            abi.decode(data, (Action, uint256, uint256, int24, int24, address));
        Vault storage v = _vaults[vaultId];

        // Collect fees into idle (a zero-liquidity modify settles the position's fees).
        if (v.liquidity > 0) _modify(v, vaultId, v.tickLower, v.tickUpper, 0);

        if (action == Action.Sync) {
            if (arg == 1) _deployIdle(v, vaultId);
        } else if (action == Action.Withdraw) {
            // arg = liquidity to remove
            if (arg > 0) {
                _modify(v, vaultId, v.tickLower, v.tickUpper, -int256(arg));
                v.liquidity -= uint128(arg);
            }
        } else if (action == Action.AddFrom) {
            // arg = liquidity to add; the depositor (`payer`) pays the pool directly.
            (BalanceDelta delta,) = poolManager.modifyLiquidity(
                v.key,
                ModifyLiquidityParams({
                    tickLower: v.tickLower, tickUpper: v.tickUpper, liquidityDelta: int256(arg), salt: bytes32(vaultId)
                }),
                ""
            );
            v.liquidity += uint128(arg);
            uint256 paid0 = _settleFrom(v.key.currency0, delta.amount0(), payer, true, v);
            uint256 paid1 = _settleFrom(v.key.currency1, delta.amount1(), payer, false, v);
            return abi.encode(paid0, paid1);
        } else {
            if (v.liquidity > 0) {
                _modify(v, vaultId, v.tickLower, v.tickUpper, -int256(uint256(v.liquidity)));
                v.liquidity = 0;
            }
            v.tickLower = newLower;
            v.tickUpper = newUpper;
            _deployIdle(v, vaultId);
        }
        return "";
    }

    /// @dev Collect fees (and optionally deploy idle tokens) for a vault.
    function _sync(uint256 vaultId, bool deploy) internal {
        Vault storage v = _vaults[vaultId];
        if (v.liquidity == 0 && !deploy) return;
        poolManager.unlock(abi.encode(Action.Sync, vaultId, deploy ? uint256(1) : 0, int24(0), int24(0), address(0)));
    }

    /// @dev Put as much idle as possible into the current range. Leftover (wrong ratio) stays idle.
    function _deployIdle(Vault storage v, uint256 vaultId) internal {
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(v.key.toId());
        uint256 a0 = v.idle0 > DEPLOY_DUST ? v.idle0 - DEPLOY_DUST : 0;
        uint256 a1 = v.idle1 > DEPLOY_DUST ? v.idle1 - DEPLOY_DUST : 0;
        uint128 liq = LiquidityAmounts.getLiquidityForAmounts(
            sqrtPriceX96, TickMath.getSqrtPriceAtTick(v.tickLower), TickMath.getSqrtPriceAtTick(v.tickUpper), a0, a1
        );
        if (liq == 0) return;
        _modify(v, vaultId, v.tickLower, v.tickUpper, int256(uint256(liq)));
        v.liquidity += liq;
    }

    /// @dev modifyLiquidity on the vault's position, then settle/take and update the vault's idle balances.
    function _modify(Vault storage v, uint256 vaultId, int24 lower, int24 upper, int256 liquidityDelta) internal {
        (BalanceDelta delta,) = poolManager.modifyLiquidity(
            v.key,
            ModifyLiquidityParams({
                tickLower: lower, tickUpper: upper, liquidityDelta: liquidityDelta, salt: bytes32(vaultId)
            }),
            ""
        );
        _applyDelta(v.key.currency0, delta.amount0(), true, v);
        _applyDelta(v.key.currency1, delta.amount1(), false, v);
    }

    /// @dev Settle a negative delta from `payer` (returns the amount paid). A positive delta (fees; zero
    ///      here because fees were just collected) is credited to the vault's idle.
    function _settleFrom(Currency currency, int128 amount, address payer, bool isToken0, Vault storage v)
        internal
        returns (uint256 paid)
    {
        if (amount < 0) {
            paid = uint256(uint128(-amount));
            currency.settle(poolManager, payer, paid, false);
        } else if (amount > 0) {
            _applyDelta(currency, amount, isToken0, v);
        }
    }

    function _applyDelta(Currency currency, int128 amount, bool isToken0, Vault storage v) internal {
        if (amount < 0) {
            uint256 owed = uint256(uint128(-amount));
            currency.settle(poolManager, address(this), owed, false);
            if (isToken0) v.idle0 -= owed;
            else v.idle1 -= owed;
        } else if (amount > 0) {
            uint256 got = uint256(uint128(amount));
            currency.take(poolManager, address(this), got, false);
            if (isToken0) v.idle0 += got;
            else v.idle1 += got;
        }
    }

    // ------------------------------------------------------------------------------------------------
    // Internals
    // ------------------------------------------------------------------------------------------------

    function _vault(uint256 vaultId) internal view returns (Vault storage v) {
        if (vaultId >= vaultCount) revert UnknownVault();
        v = _vaults[vaultId];
    }

    /// @dev Position amounts at the given price plus idle balances.
    function _totals(Vault storage v, uint160 sqrtPriceX96) internal view returns (uint256 total0, uint256 total1) {
        (total0, total1) = VaultMath.amountsForLiquidity(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(v.tickLower),
            TickMath.getSqrtPriceAtTick(v.tickUpper),
            v.liquidity,
            false
        );
        total0 += v.idle0;
        total1 += v.idle1;
    }

    /// @dev Pro-rata deposit. For `shares` new shares the payer provides exactly
    ///      liquidity * shares / supply of the position (paid to the pool) and idle * shares / supply of
    ///      the idle tokens, both rounded up in the vault's favour. Existing tokens are never moved, so the
    ///      price at deposit time can't be used against existing LPs.
    ///      `payer == address(this)` means the tokens are already held by the hook (migration).
    function _depositFrom(Vault storage v, uint256 vaultId, address payer, address to, uint256 max0, uint256 max1)
        internal
        returns (uint256 shares, uint256 paid0, uint256 paid1)
    {
        (uint160 sqrtPriceX96,,,) = poolManager.getSlot0(v.key.toId());
        uint256 supply = v.totalShares;

        if (supply == 0 || _holdsNothing(v, sqrtPriceX96)) {
            // First deposit (or an emptied vault): nobody else's tokens are at stake. Shares = value in token1 units, minus a
            // small amount locked forever; the tokens are then deployed into the starting range.
            uint256 value = VaultMath.valueInToken1(max0, max1, sqrtPriceX96);
            if (value <= MIN_SHARES) return (0, 0, 0);
            shares = value - MIN_SHARES;
            _pull(v.key.currency0, payer, max0);
            _pull(v.key.currency1, payer, max1);
            v.idle0 += max0;
            v.idle1 += max1;
            _mintShares(v, vaultId, to, shares);
            _sync(vaultId, true);
            // Start the fee benchmark from what the vault holds now.
            (uint256 t0, uint256 t1) = _totals(v, sqrtPriceX96);
            v.feeHold0PerShare = VaultMath.perShare(t0, v.totalShares);
            v.feeHold1PerShare = VaultMath.perShare(t1, v.totalShares);
            v.lastFeeAt = uint64(block.timestamp);
            return (shares, max0, max1);
        }

        shares = _proRataShares(v, sqrtPriceX96, supply, max0, max1);
        if (shares == 0) return (0, 0, 0);

        (paid0, paid1) = _addFrom(vaultId, FullMath.mulDivRoundingUp(v.liquidity, shares, supply), payer);
        uint256 in0 = FullMath.mulDivRoundingUp(v.idle0, shares, supply);
        uint256 in1 = FullMath.mulDivRoundingUp(v.idle1, shares, supply);
        _pull(v.key.currency0, payer, in0);
        _pull(v.key.currency1, payer, in1);
        v.idle0 += in0;
        v.idle1 += in1;
        paid0 += in0;
        paid1 += in1;
        if (paid0 > max0 || paid1 > max1) revert Slippage();
        _mintShares(v, vaultId, to, shares);
    }

    /// @dev True when the vault holds no tokens at all (e.g. only the locked shares remain).
    function _holdsNothing(Vault storage v, uint160 sqrtPriceX96) internal view returns (bool) {
        (uint256 t0, uint256 t1) = _totals(v, sqrtPriceX96);
        return t0 == 0 && t1 == 0;
    }

    /// @dev The most shares the maximums can buy. Starts from the vault's proportions, then checks the
    ///      exact cost (same rounding as the pool) and shrinks until it fits. Exact costs make this work at
    ///      any vault size, including a vault holding only dust after every LP left.
    function _proRataShares(Vault storage v, uint160 sqrtPriceX96, uint256 supply, uint256 max0, uint256 max1)
        internal
        view
        returns (uint256 shares)
    {
        (uint256 t0, uint256 t1) = _totals(v, sqrtPriceX96);
        shares = type(uint256).max;
        if (t0 > 0) shares = FullMath.mulDiv(max0, supply, t0);
        if (t1 > 0) shares = VaultMath.min(shares, FullMath.mulDiv(max1, supply, t1));
        if (shares == type(uint256).max) return 0;

        for (uint256 i; i < 8 && shares > 0; i++) {
            (uint256 c0, uint256 c1) = _costOf(v, sqrtPriceX96, supply, shares);
            if (c0 <= max0 && c1 <= max1) return shares;
            uint256 next = shares - 1;
            if (c0 > max0) next = VaultMath.min(next, FullMath.mulDiv(shares, max0, c0));
            if (c1 > max1) next = VaultMath.min(next, FullMath.mulDiv(shares, max1, c1));
            shares = next;
        }
        return 0;
    }

    /// @dev Exact tokens a pro-rata deposit of `shares` costs: the pool's charge for the liquidity slice
    ///      (rounded up, as the pool does) plus the idle slice (rounded up).
    function _costOf(Vault storage v, uint160 sqrtPriceX96, uint256 supply, uint256 shares)
        internal
        view
        returns (uint256 c0, uint256 c1)
    {
        uint256 liq = FullMath.mulDivRoundingUp(v.liquidity, shares, supply);
        if (liq > type(uint128).max) return (type(uint256).max, type(uint256).max);
        (c0, c1) = VaultMath.amountsForLiquidity(
            sqrtPriceX96,
            TickMath.getSqrtPriceAtTick(v.tickLower),
            TickMath.getSqrtPriceAtTick(v.tickUpper),
            uint128(liq),
            true
        );
        c0 += FullMath.mulDivRoundingUp(v.idle0, shares, supply);
        c1 += FullMath.mulDivRoundingUp(v.idle1, shares, supply);
    }

    /// @dev Add `liquidity` to the vault's position, paid by `payer`. Returns the amounts paid.
    function _addFrom(uint256 vaultId, uint256 liquidity, address payer)
        internal
        returns (uint256 paid0, uint256 paid1)
    {
        if (liquidity == 0) return (0, 0);
        bytes memory res =
            poolManager.unlock(abi.encode(Action.AddFrom, vaultId, liquidity, int24(0), int24(0), payer));
        (paid0, paid1) = abi.decode(res, (uint256, uint256));
    }

    function _mintShares(Vault storage v, uint256 vaultId, address to, uint256 shares) internal {
        if (v.totalShares == 0) {
            sharesOf[vaultId][address(0)] += MIN_SHARES;
            v.totalShares += MIN_SHARES;
        }
        sharesOf[vaultId][to] += shares;
        v.totalShares += shares;
    }

    /// @dev Burns `shares` of `owner` and moves the matching tokens out of the vault's books (not transferred).
    function _withdrawInternal(Vault storage v, uint256 vaultId, address owner, uint256 shares)
        internal
        returns (uint256 amount0, uint256 amount1)
    {
        if (shares == 0) revert ZeroShares();
        if (sharesOf[vaultId][owner] < shares) revert InsufficientShares();

        _sync(vaultId, false); // fees in first, so the leaver gets their part
        uint256 supply = v.totalShares;
        uint256 idle0Before = v.idle0;
        uint256 idle1Before = v.idle1;
        uint256 liqOut = FullMath.mulDiv(v.liquidity, shares, supply);
        if (liqOut > 0) {
            poolManager.unlock(abi.encode(Action.Withdraw, vaultId, liqOut, int24(0), int24(0), address(0)));
        }
        // Proportional slice of the idle that existed before, plus everything the removed liquidity returned.
        amount0 = FullMath.mulDiv(idle0Before, shares, supply) + (v.idle0 - idle0Before);
        amount1 = FullMath.mulDiv(idle1Before, shares, supply) + (v.idle1 - idle1Before);
        v.idle0 -= amount0;
        v.idle1 -= amount1;

        sharesOf[vaultId][owner] -= shares;
        v.totalShares = supply - shares;
    }

    function _checkRangeShape(PoolKey memory key, int24 lower, int24 upper) internal pure {
        if (
            lower >= upper || lower < TickMath.MIN_TICK || upper > TickMath.MAX_TICK
                || lower % key.tickSpacing != 0 || upper % key.tickSpacing != 0
        ) revert BadRange();
    }

    function _checkPlan(Vault storage v, Plan calldata plan, int24 tick) internal view {
        Mandate memory m = v.mandate;
        _checkRangeShape(v.key, plan.tickLower, plan.tickUpper);
        if (uint256(int256(plan.tickUpper) - int256(plan.tickLower)) > m.maxWidthTicks) revert RangeTooWide();
        int24 center = int24((int256(plan.tickLower) + int256(plan.tickUpper)) / 2);
        if (VaultMath.tickDistance(center, tick) > m.maxCenterDistanceTicks) revert RangeTooFarFromPrice();

        if (plan.bandLowerTick > plan.bandUpperTick) revert BandTooWide();
        if (uint256(int256(plan.bandUpperTick) - int256(plan.bandLowerTick)) > m.maxBandWidthTicks) {
            revert BandTooWide();
        }
        if (tick < plan.bandLowerTick || tick > plan.bandUpperTick) revert PriceOutsideBand();

        _checkBlockDeviation(v, tick);
    }

    /// @dev In-block manipulation guard: compare with the tick before this block's first swap.
    function _checkBlockDeviation(Vault storage v, int24 tick) internal view {
        BlockTick memory bt = blockStartTick[v.key.toId()];
        if (
            bt.blockNumber == block.number
                && VaultMath.tickDistance(tick, bt.tick) > v.mandate.maxBlockDeviationTicks
        ) revert PriceMovedInBlock();
    }

    /// @dev Close the period opened by record `planId`:
    ///      - track record: value per share now vs. holding the tokens the vault had at that commit;
    ///      - performance fee: performanceFeeBps of the value per share above
    ///        max(fee benchmark basket, high-water mark), paid by minting shares to the curator.
    ///        The basket and the high-water mark only reset when a fee is charged, and a fee can be
    ///        charged at most once per `feePeriod`, so committing more often can't wipe out losses.
    function _score(Vault storage v, uint256 vaultId, uint256 planId, uint160 sqrtPriceX96) internal {
        Record storage r = _records[vaultId][planId];
        (uint256 t0, uint256 t1) = _totals(v, sqrtPriceX96);
        uint256 supply = v.totalShares;
        uint256 nav = VaultMath.perShare(VaultMath.valueInToken1(t0, t1, sqrtPriceX96), supply);
        // Per-share token amounts (1e18 scale) valued at today's price: also 1e18-scaled per share.
        uint256 hold = VaultMath.valueInToken1(r.hold0PerShare, r.hold1PerShare, sqrtPriceX96);

        uint256 feeShares = _chargeFee(v, vaultId, t0, t1, sqrtPriceX96, nav);

        r.scored = true;
        r.navPerShareAtClose = nav;
        r.holdPerShareAtClose = hold;
        r.feeShares = feeShares;
        emit PlanScored(vaultId, planId, r.navPerShareAtCommit, nav, hold, feeShares);
    }

    /// @dev Performance fee: performanceFeeBps of the value per share above max(fee basket, high-water
    ///      mark), minted as shares to the curator. Resets the basket and high-water mark when charged.
    function _chargeFee(Vault storage v, uint256 vaultId, uint256 t0, uint256 t1, uint160 sqrtPriceX96, uint256 nav)
        internal
        returns (uint256 feeShares)
    {
        uint256 supply = v.totalShares;
        uint16 feeBps = v.mandate.performanceFeeBps;
        if (
            feeBps == 0 || supply == 0 || (v.feeHold0PerShare | v.feeHold1PerShare) == 0
                || block.timestamp < uint256(v.lastFeeAt) + v.mandate.feePeriod
        ) return 0;

        uint256 hurdle = VaultMath.max(
            VaultMath.valueInToken1(v.feeHold0PerShare, v.feeHold1PerShare, sqrtPriceX96), v.highWaterMark
        );
        if (nav <= hurdle) return 0;
        uint256 feePerShare = FullMath.mulDiv(nav - hurdle, feeBps, 10_000);
        // New shares f such that f * navAfter = feePerShare * supply, with navAfter = nav*supply/(supply+f).
        feeShares = FullMath.mulDiv(feePerShare, supply, nav - feePerShare);
        if (feeShares == 0) return 0;

        uint256 newSupply = supply + feeShares;
        sharesOf[vaultId][v.curator] += feeShares;
        v.totalShares = newSupply;
        v.feeHold0PerShare = VaultMath.perShare(t0, newSupply);
        v.feeHold1PerShare = VaultMath.perShare(t1, newSupply);
        v.highWaterMark = VaultMath.perShare(VaultMath.valueInToken1(t0, t1, sqrtPriceX96), newSupply);
        v.lastFeeAt = uint64(block.timestamp);
    }

    function _pull(Currency currency, address from, uint256 amount) internal {
        if (amount > 0 && from != address(this)) {
            IERC20(Currency.unwrap(currency)).safeTransferFrom(from, address(this), amount);
        }
    }

    function _push(Currency currency, address to, uint256 amount) internal {
        if (amount > 0) IERC20(Currency.unwrap(currency)).safeTransfer(to, amount);
    }
}
