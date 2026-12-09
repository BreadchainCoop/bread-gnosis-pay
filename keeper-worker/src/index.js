// Cloudflare Worker keeper for BreadCardTopUp.
//
// On every cron tick it asks the contract which users are due (`checkerRange`) and sends one
// `topUpMany` transaction per page of due users. All rules (threshold, cooldown, caps, slippage)
// are enforced onchain, so this keeper can only trigger top-ups users already agreed to; its wallet
// pays gas and nothing else.
//
// GET / returns a read-only status page (keeper address and balance, users, who is due). It never
// sends transactions, so it can be public.
//
// Env: TOPUP_ADDRESS, GNOSIS_RPC_URL, PAGE_SIZE (vars) and KEEPER_PRIVATE_KEY (secret).

import { createPublicClient, createWalletClient, decodeFunctionData, formatEther, http, parseAbi, parseEventLogs } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { gnosis } from "viem/chains";

const abi = parseAbi([
  "function userCount() view returns (uint256)",
  "function checkerRange(uint256 start, uint256 count) view returns (bool canExec, bytes execPayload)",
  "function topUpMany(address[] list)",
  "event ToppedUp(address indexed user, address indexed card, address indexed caller, uint256 breadIn, uint256 eureOut)",
  "event TopUpSkipped(address indexed user, bytes reason)",
  "event TopUpFailed(address indexed user, bytes reason)",
  "event BreadRouted(address indexed user, uint8 route, uint256 breadIn, uint256 wxdaiOut)",
]);

// Cloudflare caps outbound requests per run (50 on the free plan); each transaction costs a
// handful (simulate, estimate, send, receipt polls), so leave the rest for the next tick.
const MAX_TX_PER_RUN = 3;

// Warn in logs and on the status page when the keeper wallet is running low on gas money.
const LOW_BALANCE = 10n ** 17n; // 0.1 xDAI

function clients(env) {
  const transport = http(env.GNOSIS_RPC_URL || undefined);
  const publicClient = createPublicClient({ chain: gnosis, transport });
  const account = env.KEEPER_PRIVATE_KEY ? privateKeyToAccount(env.KEEPER_PRIVATE_KEY) : null;
  const walletClient = account ? createWalletClient({ chain: gnosis, transport, account }) : null;
  return { publicClient, walletClient, account };
}

async function dueUsers(publicClient, address, pageSize) {
  const count = await publicClient.readContract({ address, abi, functionName: "userCount" });
  const pages = [];
  for (let start = 0n; start < count; start += pageSize) {
    const [canExec, payload] = await publicClient.readContract({
      address, abi, functionName: "checkerRange", args: [start, pageSize],
    });
    if (canExec) pages.push(decodeFunctionData({ abi, data: payload }).args[0]);
  }
  return { count, pages };
}

async function run(env) {
  const address = env.TOPUP_ADDRESS;
  const pageSize = BigInt(env.PAGE_SIZE || 200);
  const { publicClient, walletClient, account } = clients(env);
  if (!account) throw new Error("KEEPER_PRIVATE_KEY secret is not set");

  const { count, pages } = await dueUsers(publicClient, address, pageSize);
  console.log(`scanned ${count} user(s); ${pages.flat().length} due`);

  let failures = 0;
  for (const due of pages.slice(0, MAX_TX_PER_RUN)) {
    // One bad page must not block the others, so each is handled on its own.
    try {
      // Simulate first so a stale result doesn't waste gas, then pad the estimate by 25%.
      // Unused gas isn't charged.
      const { request } = await publicClient.simulateContract({ address, abi, functionName: "topUpMany", args: [due], account });
      const estimate = await publicClient.estimateContractGas({ address, abi, functionName: "topUpMany", args: [due], account });
      const hash = await walletClient.writeContract({ ...request, gas: (estimate * 125n) / 100n });
      const receipt = await publicClient.waitForTransactionReceipt({ hash, timeout: 60_000, pollingInterval: 5_000 });
      console.log(`topUpMany ${hash} status=${receipt.status} gasUsed=${receipt.gasUsed}`);
      for (const ev of parseEventLogs({ abi, logs: receipt.logs })) {
        const a = ev.args;
        if (ev.eventName === "ToppedUp") console.log(`  topped up ${a.user} -> ${a.card}: ${formatEther(a.breadIn)} BREAD -> ${formatEther(a.eureOut)} EURe`);
        else if (ev.eventName === "BreadRouted") console.log(`  ${a.user}: BREAD ${a.route === 1 ? "sold on the BREAD pool" : "burned"}`);
        else if (ev.eventName === "TopUpFailed") console.log(`  failed ${a.user} (on cooldown): ${a.reason}`);
        else console.log(`  skipped ${a.user}: ${a.reason}`);
      }
    } catch (err) {
      failures++;
      console.error(`page of ${due.length} failed:`, err?.shortMessage ?? err?.message ?? err);
    }
  }
  if (pages.length > MAX_TX_PER_RUN) console.log(`${pages.length - MAX_TX_PER_RUN} page(s) left for the next run`);

  const balance = await publicClient.getBalance({ address: account.address });
  if (balance < LOW_BALANCE) console.warn(`keeper ${account.address} is low on gas: ${formatEther(balance)} xDAI`);
  if (failures) throw new Error(`${failures} page(s) failed`);
}

async function status(env) {
  const { publicClient, account } = clients(env);
  const pageSize = BigInt(env.PAGE_SIZE || 200);
  const [{ count, pages }, balance] = await Promise.all([
    dueUsers(publicClient, env.TOPUP_ADDRESS, pageSize),
    account ? publicClient.getBalance({ address: account.address }) : Promise.resolve(null),
  ]);
  return {
    contract: env.TOPUP_ADDRESS,
    keeper: account?.address ?? null,
    keeperBalanceXdai: balance == null ? null : formatEther(balance),
    keeperLowOnGas: balance != null && balance < LOW_BALANCE,
    configuredUsers: Number(count),
    dueNow: pages.flat(),
    schedule: "every 5 minutes",
  };
}

export default {
  async scheduled(_event, env, ctx) {
    ctx.waitUntil(run(env).catch((err) => {
      console.error("keeper run failed:", err?.shortMessage ?? err?.message ?? err);
      throw err;
    }));
  },

  async fetch(request, env) {
    if (new URL(request.url).pathname !== "/") return new Response("Not found", { status: 404 });
    try {
      return Response.json(await status(env), { headers: { "cache-control": "no-store" } });
    } catch (err) {
      return Response.json({ error: err?.shortMessage ?? err?.message ?? String(err) }, { status: 500 });
    }
  },
};
