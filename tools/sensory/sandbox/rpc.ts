// rpc.ts — minimal JSON-RPC over fetch for a local anvil node.
// No ethers/viem. eth_sendTransaction with unlocked/impersonated accounts
// (anvil auto-unlocks its 10 dev accounts); anvil_impersonateAccount +
// anvil_setBalance for others. Localhost-only by construction.

export type Hex = string;

export type TxRequest = {
  from: string;
  to?: string;
  data?: Hex;
  value?: bigint;
  gas?: bigint;
};

export type Log = {
  address: string;
  topics: Hex[];
  data: Hex;
  logIndex: Hex;
};

export type Receipt = {
  transactionHash: Hex;
  status: Hex; // 0x1 success, 0x0 revert
  gasUsed: Hex;
  logs: Log[];
  contractAddress: string | null;
};

function isLocal(url: string): boolean {
  try {
    const u = new URL(url);
    return u.hostname === "127.0.0.1" || u.hostname === "localhost" || u.hostname === "0.0.0.0";
  } catch {
    return false;
  }
}

export type Rpc = ReturnType<typeof makeRpc>;

export function makeRpc(url: string) {
  if (!isLocal(url)) throw new Error(`refusing non-localhost rpc url: ${url}`);
  let idc = 0;

  async function raw(method: string, params: unknown[] = []): Promise<any> {
    let res: Response;
    try {
      res = await fetch(url, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ jsonrpc: "2.0", id: ++idc, method, params }),
      });
    } catch (e) {
      throw new Error(`rpc unreachable (${method}): ${(e as Error).message}`);
    }
    const j = (await res.json()) as any;
    if (j.error) {
      const err = new Error(`${method}: ${j.error.message ?? JSON.stringify(j.error)}`);
      (err as any).rpcData = j.error.data;
      (err as any).rpcMessage = j.error.message;
      throw err;
    }
    return j.result;
  }

  async function chainId(): Promise<number> {
    return parseInt(await raw("eth_chainId"), 16);
  }

  async function getCode(addr: string): Promise<Hex> {
    return raw("eth_getCode", [addr, "latest"]);
  }

  // eth_call — returns raw return data hex. Throws with revert data attached.
  async function call(req: { to: string; data: Hex; from?: string }): Promise<Hex> {
    const o: any = { to: req.to, data: req.data };
    if (req.from) o.from = req.from;
    return raw("eth_call", [o, "latest"]);
  }

  async function getReceipt(hash: Hex): Promise<Receipt | null> {
    return raw("eth_getTransactionReceipt", [hash]);
  }

  // Send a tx from an unlocked/impersonated account and wait for the receipt.
  // Does NOT throw on revert — returns the receipt with status 0x0 so callers
  // can decode the revert reason via a paired eth_call.
  async function sendTx(req: TxRequest): Promise<{ hash: Hex; receipt: Receipt }> {
    const o: any = { from: req.from };
    if (req.to) o.to = req.to;
    if (req.data) o.data = req.data;
    if (req.value !== undefined) o.value = "0x" + req.value.toString(16);
    if (req.gas !== undefined) o.gas = "0x" + req.gas.toString(16);
    else o.gas = "0x" + (30_000_000).toString(16);
    let hash: Hex;
    try {
      hash = await raw("eth_sendTransaction", [o]);
    } catch (e) {
      // Estimation/execution revert at submission time (anvil may reject early).
      (e as any).sendReverted = true;
      throw e;
    }
    // poll receipt
    for (let i = 0; i < 600; i++) {
      const r = await getReceipt(hash);
      if (r) return { hash, receipt: r };
      await new Promise((res) => setTimeout(res, 25));
    }
    throw new Error(`no receipt for ${hash} after wait`);
  }

  async function blockTimestamp(): Promise<bigint> {
    const b = await raw("eth_getBlockByNumber", ["latest", false]);
    return BigInt(b.timestamp);
  }

  async function snapshot(): Promise<string> {
    return raw("evm_snapshot"); // hex quantity id
  }
  async function revert(id: string): Promise<boolean> {
    return raw("evm_revert", [id]);
  }

  async function increaseTime(seconds: number | bigint): Promise<void> {
    await raw("evm_increaseTime", [Number(seconds)]);
    await raw("evm_mine");
  }
  async function mine(): Promise<void> {
    await raw("evm_mine");
  }

  async function impersonate(addr: string): Promise<void> {
    await raw("anvil_impersonateAccount", [addr]);
  }
  async function setBalance(addr: string, wei: bigint): Promise<void> {
    await raw("anvil_setBalance", [addr, "0x" + wei.toString(16)]);
  }

  // callTracer trace. Anvil supports debug_traceTransaction with the built-in
  // callTracer. Returns the nested call object.
  async function traceCall(hash: Hex): Promise<any> {
    return raw("debug_traceTransaction", [hash, { tracer: "callTracer" }]);
  }

  return {
    url,
    raw,
    chainId,
    getCode,
    call,
    sendTx,
    getReceipt,
    blockTimestamp,
    snapshot,
    revert,
    increaseTime,
    mine,
    impersonate,
    setBalance,
    traceCall,
  };
}
