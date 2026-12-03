import { BaseError, ContractFunctionRevertedError, UserRejectedRequestError } from "viem";

const MESSAGES: Record<string, string> = {
  LiquidityOnlyViaVault: "This pool only accepts liquidity through VeilVault vaults.",
  NotCurator: "Only this vault's curator can do that.",
  PlanPending: "A plan is already pending. Reveal it or let it expire first.",
  NoPendingPlan: "There is no pending plan.",
  TooEarly: "Too early: the reveal window hasn't opened yet (or the last move was too recent).",
  TooLate: "Too late: the reveal window closed. Mark the plan expired.",
  NotExpiredYet: "The plan's reveal window hasn't closed yet.",
  HashMismatch: "This plan and salt don't match the commitment.",
  RangeTooWide: "The range is wider than the mandate allows.",
  RangeTooFarFromPrice: "The range's middle is too far from the current price.",
  BandTooWide: "The price-safety band is wider than the mandate allows.",
  PriceOutsideBand: "The price left the plan's safety band, so the plan can't run now.",
  PriceMovedInBlock: "The price was pushed within this block (manipulation guard).",
  BadRange: "Range ticks must be ordered multiples of the tick spacing.",
  BadMandate: "Invalid mandate.",
  Slippage: "Slippage limit hit. Try again.",
  ZeroShares: "That would mint zero shares.",
  InsufficientShares: "You don't have that many shares.",
  NoReferencePool: "No reference pool is set for this pair.",
  NoSuchRequest: "This window wasn't requested (or was already used).",
  MissingSample: "A sample of the window isn't recorded yet.",
  StaleResult: "A newer backtest result already exists.",
  BlockHashUnavailable: "That block is older than the chain's 8191-block hash history.",
};

export function friendly(e: unknown): string {
  if (e instanceof BaseError) {
    if (e.walk((x) => x instanceof UserRejectedRequestError)) return "Rejected in wallet.";
    const rev = e.walk((x) => x instanceof ContractFunctionRevertedError) as ContractFunctionRevertedError | null;
    const name = rev?.data?.errorName;
    if (name) return MESSAGES[name] ?? `Reverted: ${name}`;
    return e.shortMessage;
  }
  return e instanceof Error ? e.message : String(e);
}

/// Name of the custom error inside a revert, if any (also finds errors wrapped by the PoolManager).
export function revertName(e: unknown): string | undefined {
  if (!(e instanceof BaseError)) return undefined;
  const rev = e.walk((x) => x instanceof ContractFunctionRevertedError) as ContractFunctionRevertedError | null;
  return rev?.data?.errorName;
}
