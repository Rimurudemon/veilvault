import { createContext, useCallback, useContext, useEffect, useMemo, useState, type ReactNode } from "react";
import {
  createWalletClient, custom, numberToHex, type Abi, type Address, type ContractFunctionArgs,
  type ContractFunctionName, type EIP1193Provider, type TransactionReceipt, type WalletClient,
} from "viem";
import { chain, EXPLORER, publicClient, RPC_URL, txUrl } from "./lib/chain.ts";
import { friendly } from "./lib/errors.ts";

declare global {
  interface Window { ethereum?: EIP1193Provider }
}

export type Toast = { id: number; kind: "pending" | "ok" | "error" | "info"; title: string; body?: string; href?: string };

type WriteArgs<abi extends Abi, fn extends ContractFunctionName<abi, "nonpayable" | "payable">> = {
  address: Address;
  abi: abi;
  functionName: fn;
  args: ContractFunctionArgs<abi, "nonpayable" | "payable", fn>;
  label: string;
};

type Ctx = {
  account?: Address;
  chainOk: boolean;
  hasWallet: boolean;
  connect: () => Promise<void>;
  write: <const abi extends Abi, fn extends ContractFunctionName<abi, "nonpayable" | "payable">>(
    a: WriteArgs<abi, fn>,
  ) => Promise<TransactionReceipt | undefined>;
  toasts: Toast[];
  notify: (t: Omit<Toast, "id">) => number;
  dismiss: (id: number) => void;
  /// Bumped after every confirmed transaction so views refetch immediately.
  nonce: number;
};

const WalletCtx = createContext<Ctx | null>(null);
export const useWallet = () => useContext(WalletCtx)!;

let toastId = 0;

export function WalletProvider({ children }: { children: ReactNode }) {
  const [account, setAccount] = useState<Address>();
  const [chainId, setChainId] = useState<number>();
  const [toasts, setToasts] = useState<Toast[]>([]);
  const [nonce, setNonce] = useState(0);
  const eth = typeof window !== "undefined" ? window.ethereum : undefined;

  const dismiss = useCallback((id: number) => setToasts((t) => t.filter((x) => x.id !== id)), []);
  const notify = useCallback((t: Omit<Toast, "id">) => {
    const id = ++toastId;
    setToasts((all) => [...all.filter((x) => x.kind === "pending"), ...all.filter((x) => x.kind !== "pending")].slice(-4).concat({ ...t, id }));
    if (t.kind !== "pending") setTimeout(() => dismiss(id), t.kind === "error" ? 9000 : 6000);
    return id;
  }, [dismiss]);
  const update = useCallback((id: number, t: Omit<Toast, "id">) => {
    setToasts((all) => all.map((x) => (x.id === id ? { ...t, id } : x)));
    if (t.kind !== "pending") setTimeout(() => dismiss(id), t.kind === "error" ? 9000 : 6000);
  }, [dismiss]);

  useEffect(() => {
    if (!eth) return;
    eth.request({ method: "eth_accounts" }).then((a) => setAccount((a as Address[])[0])).catch(() => {});
    eth.request({ method: "eth_chainId" }).then((c) => setChainId(Number(c))).catch(() => {});
    const onAcc = (a: Address[]) => setAccount(a[0]);
    const onChain = (c: string) => setChainId(Number(c));
    eth.on("accountsChanged", onAcc);
    eth.on("chainChanged", onChain);
    return () => {
      eth.removeListener("accountsChanged", onAcc);
      eth.removeListener("chainChanged", onChain);
    };
  }, [eth]);

  /// Switches the wallet to Unichain Sepolia, adding the network first if the wallet doesn't know it.
  const ensureChain = useCallback(async () => {
    if (!eth) throw new Error("No wallet found. Install MetaMask or another browser wallet.");
    const current = Number(await eth.request({ method: "eth_chainId" }));
    if (current === chain.id) return;
    try {
      await eth.request({ method: "wallet_switchEthereumChain", params: [{ chainId: numberToHex(chain.id) }] });
    } catch (e) {
      const code = (e as { code?: number; data?: { originalError?: { code?: number } } }).code;
      const inner = (e as { data?: { originalError?: { code?: number } } }).data?.originalError?.code;
      if (code !== 4902 && inner !== 4902) throw e;
      await eth.request({
        method: "wallet_addEthereumChain",
        params: [{
          chainId: numberToHex(chain.id),
          chainName: "Unichain Sepolia",
          nativeCurrency: { name: "Ether", symbol: "ETH", decimals: 18 },
          rpcUrls: [RPC_URL],
          blockExplorerUrls: [EXPLORER],
        }],
      });
    }
    setChainId(chain.id);
  }, [eth]);

  const connect = useCallback(async () => {
    try {
      if (!eth) throw new Error("No wallet found. Install MetaMask or another browser wallet.");
      const a = (await eth.request({ method: "eth_requestAccounts" })) as Address[];
      setAccount(a[0]);
      await ensureChain();
    } catch (e) {
      notify({ kind: "error", title: "Couldn't connect", body: friendly(e) });
    }
  }, [eth, ensureChain, notify]);

  const wallet: WalletClient | undefined = useMemo(
    () => (eth && account ? createWalletClient({ account, chain, transport: custom(eth) }) : undefined),
    [eth, account],
  );

  const write = useCallback(async (a: WriteArgs<Abi, string>) => {
    if (!wallet || !account) {
      await connect();
      return undefined;
    }
    let id: number | undefined;
    try {
      await ensureChain();
      // Simulate first: reverts come back with the contract's reason before the wallet pops up.
      const { request } = await publicClient.simulateContract({
        account, address: a.address, abi: a.abi, functionName: a.functionName, args: a.args as readonly unknown[],
      });
      id = notify({ kind: "pending", title: a.label, body: "Confirm in your wallet…" });
      const hash = await wallet.writeContract({ ...request, account, chain } as Parameters<WalletClient["writeContract"]>[0]);
      update(id, { kind: "pending", title: a.label, body: "Waiting for Unichain…", href: txUrl(hash) });
      const receipt = await publicClient.waitForTransactionReceipt({ hash });
      if (receipt.status !== "success") throw new Error("Transaction reverted.");
      update(id, { kind: "ok", title: a.label, body: `Confirmed in block ${receipt.blockNumber}`, href: txUrl(hash) });
      setNonce((n) => n + 1);
      return receipt;
    } catch (e) {
      if (id !== undefined) update(id, { kind: "error", title: a.label, body: friendly(e) });
      else notify({ kind: "error", title: a.label, body: friendly(e) });
      return undefined;
    }
  }, [wallet, account, connect, ensureChain, notify, update]) as Ctx["write"];

  const value: Ctx = {
    account, chainOk: chainId === chain.id, hasWallet: !!eth, connect, write, toasts, notify, dismiss, nonce,
  };
  return <WalletCtx.Provider value={value}>{children}</WalletCtx.Provider>;
}
