// Keeper for BreadCardTopUp.
//
// Every INTERVAL_SECONDS it asks the contract which users are due (`checkerRange`) and, if any are,
// sends one `topUpMany` transaction per page. All rules (threshold, cooldown, caps, slippage) are
// enforced onchain, so this bot cannot move funds a user did not agree to; it only pays gas.
//
// Env:
//   GNOSIS_RPC_URL     RPC endpoint (default: https://rpc.gnosischain.com)
//   TOPUP_ADDRESS      deployed BreadCardTopUp address (required)
//   KEEPER_PRIVATE_KEY key of a wallet holding a little xDAI for gas (required unless DRY_RUN=1)
//   INTERVAL_SECONDS   poll interval (default 300)
//   PAGE_SIZE          users scanned per checker call (default 200)
//   DRY_RUN=1          only log what would be sent
//
// Usage: node keeper.mjs [--once]

import {
  createPublicClient,
  createWalletClient,
  decodeFunctionData,
  http,
  parseAbi,
  parseEventLogs,
} from "viem";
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

const rpcUrl = process.env.GNOSIS_RPC_URL ?? "https://rpc.gnosischain.com";
const address = process.env.TOPUP_ADDRESS;
const dryRun = process.env.DRY_RUN === "1";
const intervalMs = Number(process.env.INTERVAL_SECONDS ?? 300) * 1000;
const pageSize = BigInt(process.env.PAGE_SIZE ?? 200);
const once = process.argv.includes("--once");

if (!address) throw new Error("TOPUP_ADDRESS is required");
if (!dryRun && !process.env.KEEPER_PRIVATE_KEY)
  throw new Error("KEEPER_PRIVATE_KEY is required (or set DRY_RUN=1)");

const publicClient = createPublicClient({
  chain: gnosis,
  transport: http(rpcUrl),
});
const walletClient = dryRun
  ? null
  : createWalletClient({
      chain: gnosis,
      transport: http(rpcUrl),
      account: privateKeyToAccount(process.env.KEEPER_PRIVATE_KEY),
    });

const log = (...args) => console.log(new Date().toISOString(), ...args);

async function tick() {
  const count = await publicClient.readContract({
    address,
    abi,
    functionName: "userCount",
  });
  log(`scanning ${count} configured user(s)`);

  for (let start = 0n; start < count; start += pageSize) {
    const [canExec, payload] = await publicClient.readContract({
      address,
      abi,
      functionName: "checkerRange",
      args: [start, pageSize],
    });
    if (!canExec) continue;

    const { args } = decodeFunctionData({ abi, data: payload });
    const due = args[0];
    log(`due: ${due.join(", ")}`);
    if (dryRun) continue;

    // One bad page must not block the others.
    try {
      // Simulate first so a stale result does not waste gas.
      const { request } = await publicClient.simulateContract({
        address,
        abi,
        functionName: "topUpMany",
        args: [due],
        account: walletClient.account,
      });
      // Pad the estimate by 25%: a tight limit can run out on the final reentrancy-guard reset.
      // Unused gas isn't charged.
      const estimate = await publicClient.estimateContractGas({
        ...request,
        account: walletClient.account,
      });
      const hash = await walletClient.writeContract({
        ...request,
        gas: (estimate * 125n) / 100n,
      });
      const receipt = await publicClient.waitForTransactionReceipt({ hash });
      log(
        `topUpMany ${hash} status=${receipt.status} gasUsed=${receipt.gasUsed}`,
      );
      for (const ev of parseEventLogs({ abi, logs: receipt.logs })) {
        if (ev.eventName === "ToppedUp") {
          log(
            `  topped up ${ev.args.user} -> card ${ev.args.card}: ${Number(ev.args.breadIn) / 1e18} BREAD -> ${Number(ev.args.eureOut) / 1e18} EURe`,
          );
        } else if (ev.eventName === "BreadRouted") {
          log(
            `  ${ev.args.user}: BREAD ${ev.args.route === 1 ? "sold on the BREAD pool" : "burned"}`,
          );
        } else if (ev.eventName === "TopUpFailed") {
          log(`  failed ${ev.args.user} (on cooldown): ${ev.args.reason}`);
        } else if (ev.eventName === "TopUpSkipped") {
          log(`  skipped ${ev.args.user}: ${ev.args.reason}`);
        }
      }
    } catch (err) {
      log(`page at ${start} failed:`, err.shortMessage ?? err.message);
    }
  }
}

async function main() {
  do {
    try {
      await tick();
    } catch (err) {
      log("tick failed:", err.shortMessage ?? err.message);
      if (once) process.exitCode = 1;
    }
    if (!once) await new Promise((r) => setTimeout(r, intervalMs));
  } while (!once);
}

main();
