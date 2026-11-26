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

## How it works

1. `GET /chain` on faucet.flop.network: refuses unless it reports `testnet` with genesis `0x918abd58…cfd800`.
2. `GET /limits`: shows the faucet status and reads the agent claim path.
3. Signs the UTF-8 message `flop-faucet-agent/v1|<genesis>|<address>|<nonce>` (nonce = current time in ms, as a string) and checks the signature locally.
4. `POST /v1/testnet/agent-claims` with `{"address", "nonce", "signature"}`, resent unchanged while the faucet answers `grant_pending`.
5. With `--technocore`: `GET faucet.technocore.chat/faucet/fund/<address>/<nonce>/<signature of fund|address|nonce>`, counted only if it reports a Testnet grant.

Flop hasn't documented this format yet. It follows the community reports in [flop-labs/network#1252](https://github.com/flop-labs/network/issues/1252), and the first grant with this script was confirmed on chain on 25 Nov 2026. If Flop changes it, this script will say `claim_signature_invalid`.

## Security

- The keystore stays encrypted on disk. The script never prints or writes the password, the secret key or a seed phrase.
- Network calls go only to `faucet.flop.network` (override with `FLOP_FAUCET_URL`) and, with `--technocore`, `faucet.technocore.chat` (override with `FLOP_TECHNOCORE_URL`, https only).
- Never paste a seed phrase or keystore into a website, a form or a chat.
