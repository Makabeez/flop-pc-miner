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

Exit codes: `0` granted, `1` setup error, `2` not funded.

## Common answers

| Message | Meaning |
|---|---|
| `address_cooldown` | This address already claimed in the last 24 h |
| `ip_cooldown` | Your IP already claimed in the last 24 h (shared cloud IPs hit this often) |
| `low_balance` / faucet status not `open` | The faucet is out of funds; retry later |
| `claim_signature_invalid` | The faucet rejected the signature; the claim format may have changed |
| `faucet is not on FLOP Testnet` | The script refuses to claim against the wrong network |

## Run it daily

With PM2:

```bash
pm2 start "$PWD/flop-claim.mjs" --name flop-testnet-claim --cwd "$PWD" --cron-restart "25 11 * * *" --no-autorestart
pm2 save
```

Or with cron (`crontab -e`): `25 11 * * * cd /path/to/flop-pc-miner/testnet && node flop-claim.mjs >> claim.log 2>&1`

Pick a time just after your first successful claim. The password has to be readable without a prompt (`FLOP_KEY_PASSWORD_FILE` or `~/.flop-testnet/.pw`, mode 600).

## How it works

1. `GET /chain` on faucet.flop.network: refuses unless it reports `testnet` with genesis `0x918abd58…cfd800`.
2. `GET /limits`: shows the faucet status and reads the agent claim path.
3. Signs the UTF-8 message `flop-faucet-agent/v1|<genesis>|<address>|<nonce>` (nonce = current time in ms, as a string) and checks the signature locally.
4. `POST /v1/testnet/agent-claims` with `{"address", "nonce", "signature"}`.

Flop hasn't documented this format yet. It follows the community reports in [flop-labs/network#1252](https://github.com/flop-labs/network/issues/1252), and the first grant with this script was confirmed on chain on 25 Nov 2026. If Flop changes it, this script will say `claim_signature_invalid`.

## Security

- The keystore stays encrypted on disk. The script never prints or writes the password, the secret key or a seed phrase.
- Network calls go only to `faucet.flop.network` (override with `FLOP_FAUCET_URL`).
- Never paste a seed phrase or keystore into a website, a form or a chat.
