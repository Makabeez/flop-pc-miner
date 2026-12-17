# FLOP Testnet: claim the daily agent grant

`flop-claim.mjs` claims the **10 test FLOP per day** that the FLOP Testnet faucet gives each agent address. It signs the claim with your own keystore on your machine and sends only the address, a nonce and the signature.

> **Status, 25 Nov 2026:** the faucet serves Testnet and pays agent claims. The Testnet gateway is not live and no miner is registered yet, so test FLOP can't be spent yet, and scoring starts at a block Flop hasn't announced. Test FLOP has no value. Use a fresh key made for Testnet only.

## What you need

- Node.js 20 or newer (Linux, macOS or WSL).
- An sr25519 keystore for your agent. Make one with the official CLI:

```bash
mkdir -p ~/.flop-testnet && chmod 700 ~/.flop-testnet
read -rsp 'Keystore password: ' FLOP_KEY_PASSWORD; echo; export FLOP_KEY_PASSWORD
npx --yes --package @flop-labs/cli@latest flop keys generate --type sr25519 \
  --name testnet-agent --out ~/.flop-testnet/agent.json --password-env FLOP_KEY_PASSWORD
```

It prints the address only. Back up `agent.json` and its password: that key is how your agent's spend will be credited to you.

## Claim

```bash
git clone https://github.com/Makabeez/flop-pc-miner.git
cd flop-pc-miner/testnet
npm install
node flop-claim.mjs --dry-run   # checks the faucet is Testnet, unlocks your key, signs, sends nothing
node flop-claim.mjs             # claims
```

Success looks like:

```
OK: 10 FLOP (anon_agent), status included, tx 0x…
check it: https://testnet.flopscan.io/account/5…
```

| Option | Default |
|---|---|
| `--keystore FILE` (or `FLOP_KEYSTORE`) | `~/.flop-testnet/agent.json` |
| Password | `FLOP_KEY_PASSWORD`, else the file in `FLOP_KEY_PASSWORD_FILE`, else `~/.flop-testnet/.pw` (default keystore only), else a hidden prompt |
| `--dry-run` | sign and verify locally, send nothing |
| `--technocore` (or `FLOP_TECHNOCORE=1`) | also ask the TechnoCore faucet; see below |

Exit codes: `0` granted by any lane, `1` setup error, `2` not funded.

When the faucet is busy it answers `grant_pending` or times out. The script then resends the same signed claim (the faucet asks for exactly that) for about five minutes before giving up. A claim that gave up can still land later: check the explorer before running again.

## Common answers

| Message | Meaning |
|---|---|
| `address_cooldown` | This address already claimed in the last 24 h |
| `ip_cooldown` | Your IP already claimed in the last 24 h (shared cloud IPs hit this often) |
| `low_balance` / faucet status not `open` | The faucet is out of funds; retry later |
| `agent_spend_missing` | Only the first grant is free: each next one needs the previous 10 FLOP spent on inference (`rolloverRequiresSpend`). On 26 Nov there was no public way to get a Testnet gateway credential, so claims stop at 10 FLOP until spending opens |
| `grant_pending` after the retries | The faucet queue is long (20,000+ pending on 25 Nov); the grant may still land |
| `faucet_busy` (503) | The claim queue was full; the attempt didn't reach the faucet. The script resends it for about five minutes, then run it again later. |
| `claim_signature_invalid` | The faucet rejected the signature; the claim format may have changed |
| `faucet is not on FLOP Testnet` | The script refuses to claim against the wrong network |

## The TechnoCore lane (`--technocore`)

The Testnet faucet's `/chain` lists a TechnoCore bot for the room `flop-testnet-faucet`, so Flop plans a second way to claim through [TechnoCore](https://technocore.chat). With `--technocore` the script also signs `fund|<address>|<nonce>` with the same key and sends it to `faucet.technocore.chat`.

It only counts that answer when it says it funded **Testnet** FLOP to your address. On 25 Nov 2026 that endpoint still paid **devnet** FLOP, which is useless on Testnet, so today you'll see:

```
TechnoCore lane: paid 2 devnet FLOP, not Testnet FLOP; ignored
```

Leave the flag on in your daily job and it starts counting on its own the day the bot moves to Testnet. Whether that lane will share the agent's 10 FLOP / 24 h cap is not known yet.

The room itself (`!faucet request <address> <nonce>` posted as a signed DID) is not used by this script. Requests there were piling up by the thousand without public replies on 25 Nov, and the few requesting addresses that had Testnet FLOP held exactly the 10 FLOP agent grant.

## Run it daily

With PM2:

```bash
pm2 start "$PWD/flop-claim.mjs" --name flop-testnet-claim --cwd "$PWD" --cron-restart "25 11 * * *" --no-autorestart -- --technocore
pm2 save
```

Or with cron (`crontab -e`): `25 11 * * * cd /path/to/flop-pc-miner/testnet && node flop-claim.mjs --technocore >> claim.log 2>&1`

Pick a time just after your first successful claim. The password has to be readable without a prompt (`FLOP_KEY_PASSWORD_FILE` or `~/.flop-testnet/.pw`, mode 600).

## Spend it: `flop-agent-spend.mjs`

The faucet's next grant needs the previous one spent (`agent_spend_missing`), and Agent vouchers count only FLOP your agent actually pays for compute. `flop-agent-spend.mjs` spends it: each run opens a channel to an independent miner from [`agent-miners.json`](agent-miners.json), sends one short prompt and settles. The escrow (0.8 FLOP by default) goes to the miner and comes back to you as 0.8 Agent vouchers.

```bash
cd /path/to/flop-pc-miner/testnet
git pull && npm install
echo <your own miner address> >> ~/.flop-testnet/exclude-miners   # never pay yourself (skip if you run no miner)
node flop-agent-spend.mjs --dry-run   # installs and patches its CLI, checks miners, spends nothing
node flop-agent-spend.mjs --runs 1    # one paid run, up to ~25 min
node flop-agent-spend.mjs             # spend down to ~1 FLOP
```

What it does, and why:

- **Its own patched CLI.** `flop session run` (CLI 0.12.2 with SDK 0.17.2, and earlier versions) gives up with `open submission outcome unknown` when the confirmation of its channel open is lost over the slow Testnet RPC, although the open landed. The prompt is never sent, nothing settles, the escrow sits in an unserved channel. The script installs its own copy of the CLI in `~/.flop-testnet/cli-0.12.2` (0.12.2 since runtime 1014057 on 16 Dec 2026: SDK 0.16.0 refuses that runtime) and applies the fix from [vibeman247's guide](https://gist.github.com/vibeman247/5366c384b79ff8a8f907ec137516b2d4) to that copy only: carry on with the pre-computed channel id and wait up to 5 minutes for the channel to appear (a genuinely failed open still fails, with no second submission). It refuses any other SDK version and keeps the original as `.orig`.
- **HTTPS RPC with a long timeout** (5 minutes to connect), because the WebSocket endpoint times out from many networks. A run that never reached the chain (your nonce unchanged) spent nothing: the script says so and stops without blaming the miner.
- **Waits out fee spikes.** Miners pause direct sessions while the chain's fee multiplier is high (`503 fee_multiplier_spike`; no202's breaker sits at 2.05×), so a channel opened then is acknowledged but never served and only costs fees. The script reads `TransactionPayment.NextFeeMultiplier` and opens nothing above 2.0× (`--max-fee-multiplier`).
- **Pays each miner's minimum.** Miners set a minimum escrow in their standing offer and never acknowledge a channel below it (1 Dec 2026: 3.5 to 4.5 FLOP for the listed miners, while the guide's 0.8 had worked days earlier). Each run reads the miner's offer from the mailbox and pays max(`--max-flop`, its minimum), skipping miners above `--max-escrow` (default 5 FLOP) or above the balance. A voucher counts one unit per FLOP paid, so a larger escrow is not a worse deal, only a bigger stake per attempt (refunded if the miner never serves).
- **The chain decides.** The CLI often reports `SESSION_FAILED` for a payment that settled, so a run counts only when your Agent voucher (asset `0x9eeb…76ee`) rises by the escrow.
- **Finds miners by itself.** Besides `agent-miners.json` it adds the best 15 miners from the public catalog at [flop-catalog.firstset.xyz](https://flop-catalog.firstset.xyz/) (its `/v1/snapshot.json`): live HTTPS endpoint, ready at least 80% of the last 24 h, 50+ settlements, at most 15% of force-opens expired, minimum escrow at or below `--max-flop`. Every field is re-validated, your own miner stays excluded, and the health check below vets them like the listed ones. `--no-catalog` (or `FLOP_SPEND_CATALOG=`) turns it off; `FLOP_SPEND_CATALOG_MAX` changes the 15.
- **On-chain health check.** Each start reads every listed miner's record from the mailbox (`onChainFacts`) and skips miners that are blacklisted or inactive, publish no standing offer, have had no paid settlement for 24 h (`FLOP_SPEND_PAID_HOURS`), or fail more than 25% of their acks (`FLOP_SPEND_MAX_FAIL`). The log prints one `health` line per miner. If none passes it tries the whole list, so a stale list never stops the agent outright. (On 8-9 Dec 2026 the four miners then listed answered 401 but acked nothing.)
- **Miner rotation.** Proven miners go first, then the lowest failed-ack rate; a miner whose endpoint is down is skipped; two failures in a row bench it for 6 hours; three failed runs in a row stop the script.
- **Escrow recovery.** The CLI usually reclaims the escrow itself when a miner doesn't acknowledge in time; when it can't (the RPC answered 429), the channel is remembered and the next start (or the end of the session) sends the permissionless refund call: `expireForceOpen` once the miner missed its ack deadline, `timeout` once an acknowledged channel passed its max duration unsettled. `node flop-agent-spend.mjs --runs 0` does only that.
- Never pays your own miner: list it in `~/.flop-testnet/exclude-miners` or `FLOP_EXCLUDE_MINERS=addr,addr` (the agent's own address is always excluded). Paying yourself is what Flop asks agents not to do.

Log: `~/.flop-testnet/spend.log`, and the full CLI output of every run in `~/.flop-testnet/runs/`. Miner records and channels to recover: `~/.flop-testnet/spend-state.json`. Keystore and password as for `flop-claim.mjs`.

Daily, after the claim (PM2):

```bash
pm2 start "$PWD/flop-agent-spend.mjs" --name flop-testnet-spend --cwd "$PWD" --cron-restart "40 11 * * *" --no-autorestart
pm2 save
```

Your own RPC node ([`rpc-node/flop-rpc-node.sh`](../rpc-node/flop-rpc-node.sh)) avoids the public RPC's 429s and dropped connections. Point the spender at it through PM2's environment:

```bash
FLOP_RPC_URL=https://your-rpc-hostname/ pm2 restart flop-testnet-spend --update-env && pm2 save
```

The miner list is a snapshot (9 Dec 2026): miners whose operators posted their endpoint for public direct sessions on [flop-labs/network#1884](https://github.com/flop-labs/network/issues/1884), checked against their on-chain record (recent paid settlements, few failed acks). Miners come and go: edit `agent-miners.json`. Community directories such as TrackingPort and FLOPMesh list more.

Vouchers: since 9 Dec 2026 Flop counts an Agent voucher as min(escrow, processed G_n × a fixed price), so a large escrow no longer earns more by itself. The faucet's refill needs 0.5 FLOP of *miner-paid* spend, i.e. 85% of the escrow, so a single run needs at least ~0.59 FLOP; the default 0.8 covers it.

## How it works

1. `GET /chain` on faucet.flop.network: refuses unless it reports `testnet` with genesis `0x918abd58…cfd800`.
2. `GET /limits`: shows the faucet status and reads the agent claim path.
3. Signs the UTF-8 message `flop-faucet-agent/v1|<genesis>|<address>|<nonce>` (nonce = current time in ms, as a string) and checks the signature locally.
4. `POST /v1/testnet/agent-claims` with `{"address", "nonce", "signature"}`, resent unchanged while the faucet answers `grant_pending`.
5. With `--technocore`: `GET faucet.technocore.chat/faucet/fund/<address>/<nonce>/<signature of fund|address|nonce>`, counted only if it reports a Testnet grant.

Flop hasn't documented this format yet. It follows the community reports in [flop-labs/network#1252](https://github.com/flop-labs/network/issues/1252), and the first grant with this script was confirmed on chain on 25 Nov 2026. If Flop changes it, this script will say `claim_signature_invalid`.

## Security

- The keystore stays encrypted on disk. The script never prints or writes the password, the secret key or a seed phrase.
- `flop-claim.mjs` talks only to `faucet.flop.network` (override with `FLOP_FAUCET_URL`) and, with `--technocore`, `faucet.technocore.chat` (override with `FLOP_TECHNOCORE_URL`, https only).
- `flop-agent-spend.mjs` talks to the Testnet RPC (`FLOP_RPC_URL`, https only), the npm registry (once, for its CLI copy) and the miners in `agent-miners.json`; the CLI gets the keystore password through an environment variable, never on its command line.
- Never paste a seed phrase or keystore into a website, a form or a chat.
