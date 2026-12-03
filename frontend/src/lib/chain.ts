import { createPublicClient, http, type Address, type Hex } from "viem";
import { unichainSepolia } from "viem/chains";
import { deployment } from "../generated/deployment.ts";

export const chain = unichainSepolia;
/// Override with VITE_RPC_URL (e.g. an anvil fork for local testing).
const envRpc = (import.meta as { env?: Record<string, string | undefined> }).env?.VITE_RPC_URL ?? (typeof process !== "undefined" ? process.env.VITE_RPC_URL : undefined);
export const RPC_URL = envRpc || chain.rpcUrls.default.http[0];
export const EXPLORER = chain.blockExplorers.default.url;

export const publicClient = createPublicClient({ chain, transport: http(RPC_URL, { batch: true }) });

export const addresses = {
  hook: deployment.hook as Address,
  backtest: deployment.backtest as Address,
  poolManager: deployment.poolManager as Address,
  swapRouter: deployment.swapRouter as Address,
  token0: deployment.token0 as Address,
  token1: deployment.token1 as Address,
};
export const referencePoolId = deployment.referencePoolId as Hex;

export const txUrl = (hash: string) => `${EXPLORER}/tx/${hash}`;
export const addressUrl = (a: string) => `${EXPLORER}/address/${a}`;
export const blockUrl = (n: number | bigint) => `${EXPLORER}/block/${n}`;
