# BREAD → Rebind card auto top-up

Keep a [Rebind](https://rebind.co) debit card funded from [BREAD](https://breadchain.xyz) on Gnosis Chain.

A BREAD holder sets one rule, such as *"when my card has less than €50, refill it to €200"*. When the card
runs low, BREAD is turned into xDAI (sold on the Curve BREAD pool when that pays at least 1:1, burned
otherwise), swapped to EURe on Curve and sent to the card. The BREAD stays in the
holder's wallet until a top-up needs it.

Rebind runs on Gnosis Pay infrastructure: the card spends Monerium EURe from a self-custodial account on Gnosis
Chain. That account's address is the "card address" used here.

## Deployment

| Network | BreadCardTopUp |
| --- | --- |
| Gnosis Chain (100) | [`0xF2493cad967dd8Db39D6eA3EE34cd415E751E2F0`](https://gnosis.blockscout.com/address/0xF2493cad967dd8Db39D6eA3EE34cd415E751E2F0) (source verified on [Sourcify](https://repo.sourcify.dev/100/0xF2493cad967dd8Db39D6eA3EE34cd415E751E2F0)) |

Deployed in tx [`0xede346cb…`](https://gnosisscan.io/tx/0xede346cb5132478d53d91f2534c3fdf129333209152a8a0430c92bd783c61f45),
block 49702850. The contract has no owner, so the deployer address has no special rights.

v1 (`0xE4f63098e48D72c9831e974284C0E377F7098772`, burn-only, before the security fixes) is retired: it never had
any users, and the page and keeper no longer use it.

## How it works

```
                                    ┌─ Curve BREAD/WXDAI (if it pays ≥ 1:1) ─┐
user wallet ──BREAD──▶ BreadCardTopUp                                         ├─▶ WXDAI
                                    └─ burn 1:1 ──▶ xDAI ──wrap ─────────────┘     │ Curve 3pool
                                                                                   ▼
                                     Rebind card ◀──EURe── Curve EURe-3Crv ◀──── x3CRV
```

The BREAD leg picks whichever pays more. When the BREAD/WXDAI pool quotes at least 1 WXDAI per BREAD, the
BREAD is sold there with `min_dy = breadIn`, so it stays in circulation and the user never gets less than a
burn would give. Otherwise it is burned 1:1. A deeper, balanced BREAD pool means more top-ups keep their BREAD
in circulation.

1. The user **approves** BREAD for the contract. The approval is the total budget, and top-ups stop when it runs out.
2. The user **saves a rule** with `setConfig(card, threshold, target, maxBreadPerTopUp, minInterval, maxSlippageBps)`.
3. A **keeper** calls `topUp(user)` (or `topUpMany`) when a card is low. Anyone can call it, because the contract
   checks every condition onchain:
   - the card's EURe balance is below `threshold`
   - at least `minInterval` has passed since the last top-up (minimum 1 hour)
   - it spends at most `maxBreadPerTopUp`, and never more than the user's balance or allowance
   - the swap returns at least the Curve EMA-oracle price minus `maxSlippageBps` (0.3–5%), measured on the
     EURe that actually arrives
   - each top-up spends at least 1 BREAD (smaller shortfalls are rounded up)
4. The card receives about `target − balance` EURe.

`setConfig` rejects card addresses that would strand EURe (this contract, the tokens and the pools).
In `topUpMany`, each top-up gets a fixed 1M gas. A top-up that was due but failed puts that user on cooldown,
so a card that keeps failing doesn't take a batch slot on every keeper run.

The contract has no owner, no upgrade path and no admin functions, and it holds no funds between transactions.
To stop top-ups, call `clearConfig()` or revoke the BREAD approval.

## Repository layout

| Path | What |
| --- | --- |
| `src/BreadCardTopUp.sol` | The contract |
| `test/BreadCardTopUp.t.sol` | Fork tests against live Gnosis Chain state |
| `script/Deploy.s.sol` | Deployment script; addresses are in `script/GnosisAddresses.sol` |
| `frontend/` | Static page to approve a budget, save a rule, view status and top up manually |
| `keeper/` | Node bot that calls `topUpMany` for every card that is due |

## Contracts used (Gnosis Chain)

| | Address |
| --- | --- |
| BREAD | `0xa555d5344f6FB6c65da19e403Cb4c1eC4a1a5Ee3` |
| EURe (Monerium v2) | `0x420CA0f9B9b604cE0fd9C18EF134C705e5Fa3430` |
| WXDAI | `0xe91D153E0b41518A2Ce8Dd3D7944Fa863463a97d` |
| Curve 3pool / x3CRV | `0x7f90122BF0700F9E7e1F688fe926940E8839F353` / `0x1337BedC9D22ecbe766dF105c9623922A27963EC` |
| Curve EURe-3Crv | `0x056C6C5e684CeC248635eD86033378Cc444459B0` |
| Curve BREAD / WXDAI | `0xf3D8F3dE71657D342db60dd714c8a2aE37Eac6B4` |

## Development

Requires [Foundry](https://book.getfoundry.sh/).

```bash
git submodule update --init --recursive
```

```bash
GNOSIS_RPC_URL=https://rpc.gnosischain.com forge test -vv
```

### Deploy

```bash
GNOSIS_RPC_URL=https://rpc.gnosischain.com forge script script/Deploy.s.sol --rpc-url gnosis --broadcast --account <keystore-name>
```

Then set `DEFAULT_TOPUP_ADDRESS` in `frontend/index.html`, or open the page with `?contract=0x…`.

### Frontend

A plain static page with no build step. viem is bundled into `frontend/vendor/viem.js`. Pushes to `main` that
touch `frontend/` publish it to GitHub Pages.

```bash
python3 -m http.server -d frontend 8080
```

For local testing against an `anvil --fork-url … --chain-id 100` fork, add `&rpc=http://127.0.0.1:8545` to the URL.

## Running the keeper

All rules are enforced onchain, so the keeper only pays gas. It can't move funds a user did not agree to.
A top-up costs about 650k gas.

### Live: Cloudflare Worker (`keeper-worker/`)

The production keeper is a Cloudflare Worker, `bread-topup-keeper`, that runs every 5 minutes. On each run it
calls `checkerRange` and sends a `topUpMany` for any cards that are due, with gas estimates padded by 25%.

- **Status:** `GET /` on the Worker returns read-only JSON with the keeper address, its xDAI balance (and a
  low-gas flag under 0.1 xDAI), the number of configured users and who is due now. It never sends
  transactions.
- **Keeper wallet:** `0xAa0543F29AEB67036e009034130395A3E5130497`. It holds only xDAI for gas. Its key is the
  Worker secret `KEEPER_PRIVATE_KEY`, and no other copy is kept. To rotate it, set a new secret and fund the
  new address.

```bash
cd keeper-worker && npm install
```

```bash
npx wrangler secret put KEEPER_PRIVATE_KEY
```

```bash
npm run deploy
```

To test locally against an anvil fork, run `npx wrangler dev --test-scheduled --var GNOSIS_RPC_URL:http://127.0.0.1:8545`
with the key in `.dev.vars`, then `curl "http://127.0.0.1:8787/__scheduled?cron=*/5+*+*+*+*"`.

### Option A: Gelato Automate (no server)

The contract is a Gelato resolver. Create a task in the Gelato app on Gnosis Chain:

- **Target contract:** the deployed `BreadCardTopUp`
- **Resolver:** the same contract, function `checker()`. Once there are many users, use
  `checkerRange(start, count)` with one task per page.
- **Execute:** the payload the resolver returns, which is a `topUpMany(address[])` call

### Option B: the Node bot

```bash
cd keeper && npm install
```

```bash
TOPUP_ADDRESS=0x… KEEPER_PRIVATE_KEY=0x… node keeper.mjs
```

Optional: `GNOSIS_RPC_URL`, `INTERVAL_SECONDS` (default 300), `PAGE_SIZE` (default 200), `DRY_RUN=1`, and
`--once` to run a single pass, for example from cron.

## Known limits

- **Pricing:** the swap is priced against Curve's EMA oracle and assumes 1 xDAI ≈ $1 inside the 3pool. If the
  pool drifts more than the user's slippage tolerance away from the oracle, top-ups revert until it recovers.
- **Single route:** all top-ups go through the Curve EURe-3Crv pool (about $220k TVL as of Dec 2026). That's
  fine for card-sized amounts, but large top-ups will hit the slippage floor.
- **Front-running:** anyone can trigger a due top-up, so an attacker can move the Curve pools, trigger it and
  move them back in one transaction, taking up to the user's slippage tolerance. Real swap cost is about 0.01%,
  so the page defaults to the 0.3% minimum, where this is unprofitable for top-ups below roughly €2,000.
- **Euro and dollar:** BREAD tracks the dollar, the card spends euros. Each refill converts at the market
  rate, so the BREAD needed per euro moves with EUR/USD. The page sets the per-top-up cap 25% above a full
  refill so normal moves don't leave the card short.
- **Euro cards only:** the contract delivers EURe. A card account that spends another currency can't use it.
- **EURe v1/v2:** the Curve pool holds EURe v1, which shares balances with v2 today. If Monerium ever split
  them, top-ups would revert (the contract checks the EURe that actually arrives) rather than lose funds.
- **One card per wallet:** each BREAD wallet has one rule and one card.
- **No audit:** this code has not been audited.
