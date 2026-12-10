# Mine FLOP Testnet on a home PC

`flop-testnet-miner.sh` runs Flop's official Testnet miner pack (`flop-miner-pack-testnet-20261128`) in the same `flop-miner` WSL distro as the devnet miner, and adds what a home PC needs:

- **A model that fits your card.** The pack's default, Qwen3-8B, needs a 24 GB GPU. This script picks the largest model your card fits: **Qwen3-1.7B** on 16 GB cards, **Qwen3-4B** from about 18.8 GB, and Qwen3-8B on request. All three are Verified on Testnet with a decode policy the chain allowlists (checked 26 Nov 2026).
- **A fixed public name** through a named Cloudflare tunnel on your own domain. Testnet doesn't accept quick tunnels, because the gateway loses a miner whose address changes on restart. Nothing on your network is opened.
- **No wasted sponsorship.** The script loads the model on your GPU before asking for a sponsor, and asks only while the sponsor reports `open`. An automatically sponsored miner that doesn't calibrate within 12 hours loses its stake.

> **Status, 8 Dec 2026:** script 0.2.12. Runs end to end on the author's RTX 5080 (Qwen3-1.7B): sponsored, calibrated (cap 53,000 GFLOP/s), settling paid sessions and free-API traffic since 3 Dec. Flop's on-chain reward campaign went live at block #448,897 (30 Nov 2026, 06:51 UTC); work before it earns nothing. Test FLOP has no value.

## What you need

- The devnet setup from the [README](README.md) up to step 3 (`flop-miner` distro with Docker and the NVIDIA toolkit). You don't have to run the devnet miner.
- A domain managed in your Cloudflare account (the free plan is fine). The miner gets a name on it, for example `flop-miner.example.com`.
- A GPU with enough memory for the model, as `nvidia-smi` reports it:

| `MODEL=` | Model | GPU memory needed | Cards |
|---|---|---|---|
| `1.7b` (default under ~18.8 GB) | Qwen3-1.7B | 9,301 MiB (uses 65% of a 16 GB card, leaving ~5 GB to Windows; runs on the RTX 5080 test PC) | 16 GB cards (RTX 4080/5080, 4060 Ti 16 GB); 12 GB untested |
| `4b` (default from ~18.8 GB) | Qwen3-4B | 18,808 MiB (measured, see below) | 20 GB and up (RTX 3090/4090, 24 GB) |
| `8b` | Qwen3-8B (the pack's default) | 23,774 MiB | 24 GB (RTX 3090/4090) and up |

The pack's own rule is weights plus the KV cache for one full 40,960-token context, divided by the default `GPU_MEMORY_UTILIZATION` of 0.9. It leaves out the model backend's own working memory, which is large: on 30 Nov an RTX 5080 measured Qwen3-4B at 11,172 MiB for weights plus working memory, and 5,755 MiB of KV cache for the context the decode policy requires, so 16,927 MiB of budget, or a card of 18,808 MiB at 0.9. **No 16 GB card runs Qwen3-4B**, however little Windows uses. The 8B figure is Flop's and untested here.

A note on traffic: rewards follow work actually served, and on 26 Nov the Testnet gateway routed only Qwen3-8B and Qwen3-14B. A 4B or 1.7B miner calibrates and gets listed, but it may get little traffic until agents ask for those models.

## Install

1. Get the latest repo (`git pull` in your copy, or download the ZIP again) and re-run the installer. It now also copies `flop-testnet-miner.sh` and adds three **FLOP Testnet** shortcuts:

```powershell
cd $HOME\Downloads\flop-pc-miner
powershell -ExecutionPolicy Bypass -File .\windows\install.ps1
```

2. Set it up with your public name. This downloads the pack, creates a new Testnet account, pulls the images (about 23 GB for the backend the first time), downloads the model and checks it against the chain, then loads it on your GPU once to prove it fits:

```powershell
wsl -d flop-miner --cd ~ -- bash -lc "MINER_HOST=flop-miner.example.com ./flop-testnet-miner.sh setup"
```

At the end it sets up the tunnel. It prints a Cloudflare link: open it in your Windows browser, pick your domain and click **Authorize**. The script creates the tunnel, points the name at it, and then deletes the account certificate (running needs only the tunnel's own credentials).

3. Back up the account, off this PC. Three files are the miner (`signer`, `session-keys/enclave.seed`, `audit-keys/evidence.key` in `/opt/flop-testnet`): losing them loses it, and anyone holding them controls it. `backup` packs them into one file encrypted with a passphrase you choose (AES-256, gpg), asks for the passphrase twice and checks the file opens, then you copy it to Windows and on to your cloud drive:

```powershell
cd $HOME\Downloads\flop-pc-miner
powershell -ExecutionPolicy Bypass -File .\windows\testnet-backup.ps1
```

It brings the file to your Downloads folder through the WSL session, checks its SHA-256 on both sides, and only then deletes the copy inside Linux.

Upload the file from Downloads to your cloud drive, then delete it from Downloads. To restore on a fresh setup: copy it into the distro, then `gpg -d flop-testnet-backup-….tar.gpg | sudo tar -xf - -C /opt/flop-testnet` before running setup.

## Start

Double-click **FLOP Testnet - Start**, or:

```powershell
wsl -d flop-miner --cd ~ -- ./flop-testnet-miner.sh start
```

The first time, it reads `https://faucet.flop.network/limits`. If the sponsor isn't `open` (or has no spendable FLOP), it stops with exit code 3 and starts or signs nothing: try again later, never in a loop. When the sponsor is open it:

1. stops the devnet miner if it runs (they share the GPU),
2. asks the sponsor to register the miner and post its stake (about 35,000 test FLOP, locked, plus 250 FLOP for fees),
3. starts the tunnel, the model backend and the worker,
4. checks that `https://<your name>/session/info` answers 401 without the token, as it should.

Calibration then runs by itself: 64 jobs and at least 600 blocks. Keep the PC on until **FLOP Testnet - Status** shows an accepted calibration. After that you can stop and start it whenever you like; the sponsorship stays.

## Autostart

`windows/testnet-autostart.ps1` registers a **FLOP Testnet Autostart** task. At logon (and every 30 minutes if it isn't running) it runs `flop-testnet-miner.sh keepalive` in the distro, without a window. Every 10 minutes the loop starts the miner if it is down. Before the first sponsorship it runs `start` only while the sponsor is open, which is the same check as by hand, so it is safe to leave on while you wait. After that it brings the miner back after every reboot. **FLOP Testnet - Stop** pauses it, **FLOP Testnet - Start** resumes it.

```powershell
cd $HOME\Downloads\flop-pc-miner
powershell -ExecutionPolicy Bypass -File .\windows\testnet-autostart.ps1           # install or update
powershell -ExecutionPolicy Bypass -File .\windows\testnet-autostart.ps1 -Remove   # remove
wsl -d flop-miner -- sudo tail /opt/flop-testnet/keepalive.log                     # what it did
```

While the miner runs, the loop also checks that the miner's own Docker network can reach Flop's mailbox. After Windows sleep or a network change, that network can stop connecting out while the PC itself still can; the miner then stays "up" but misses every channel. After two failed checks in a row (20 minutes), with the PC itself still reaching the mailbox, it restarts Docker and the miner, up to 3 times, then logs that you should run `wsl --shutdown`.

It warns if a devnet autopilot task is still enabled: that one would put the devnet miner back on the GPU.

After updating the script, restart the loop so it runs the new version: `wsl -d flop-miner -u root -- pkill -f "flop-testnet-miner.sh keepalive"`, then `Start-ScheduledTask "FLOP Testnet Autostart"` in PowerShell.

## Daily use

| Command | Shortcut | What it does |
|---|---|---|
| `./flop-testnet-miner.sh start` | FLOP Testnet - Start | sponsor if needed, then start everything |
| `./flop-testnet-miner.sh status` | FLOP Testnet - Status | registration, stake, calibration, sponsor, gateway catalog, tunnel, and Flop's own self-check |
| `./flop-testnet-miner.sh logs` | (Start follows it) | worker log |
| `./flop-testnet-miner.sh down` | FLOP Testnet - Stop | stop worker, backend and tunnel |
| `./flop-testnet-miner.sh update` | | newest official images, decode policy re-check; a new backend is GPU-tested with the miner stopped and rolled back to the previous images if it does not fit; restart |
| `./flop-testnet-miner.sh retire` | | deregister on chain; the sponsored stake goes back to the sponsor |
| `./flop-testnet-miner.sh backup` | | encrypted backup of the miner's secrets |
| `./flop-testnet-miner.sh offer` | | set the minimum an agent pays per session (`MIN_ESCROW`, default 0.5 FLOP) and answer on-demand offer requests |
| `./flop-testnet-miner.sh keepalive` | (Autostart task) | the autostart loop |

`status` runs Flop's `self-check.sh`. Its first FAIL line is the reason the gateway doesn't list your miner.

**What you earned:** open your account on the explorer (`status` prints the link) and look at **Voucher balances → Miner inference fee** and **Pending block reward**. The **Compute Channels** tab lists the agents that opened channels to you. The explorer's "Balance" line can lag behind the chain (on 30 Nov it showed 0 while the account held 245 FLOP).

## Switch model

Rewards follow work served, and agents send far more work to some models than others: in the week to 30 Nov, flopscan's model usage showed Qwen3-4B serving about 750 times the work of Qwen3-1.7B on a similar number of channels. So run the largest model your card fits (see the table above: on a 16 GB card that is Qwen3-1.7B).

The registration, the sponsored stake and the calibrated cap belong to the miner account, not the model, so a switch keeps them. It costs the new model's download and a few minutes offline. Stop the miner first (setup refuses a model change on a running miner; its GPU memory is needed for the load test):

```powershell
wsl -d flop-miner --cd ~ -- ./flop-testnet-miner.sh down
wsl -d flop-miner --cd ~
```
```bash
MODEL=4b ./flop-testnet-miner.sh setup && ./flop-testnet-miner.sh start
```

If the GPU test fails, nothing changed on chain; go back with `MODEL=1.7b ./flop-testnet-miner.sh setup && ./flop-testnet-miner.sh start` (no download, its GPU test is remembered). Don't leave the miner on settings whose test failed: it stays stopped until one of these lines succeeds.

## What a session pays you

An agent opens a channel against your **standing offer**, which the worker publishes to the mailbox every 5 minutes, and the session pays you its escrow. The pack's default offer asks a minimum escrow of its floor, about 0.00000002 FLOP, so an agent can open and settle a session with you for next to nothing. On 2 Dec 2026, 37 of the 100 Qwen3-1.7B offers in the mailbox still asked that floor; the median asked 0.5 FLOP and the top quarter 4.5 to 30 FLOP. Faucet-funded agents get 1 FLOP a day, so above ~0.9 FLOP a miner shuts all of them out.

Since 0.2.9 setup asks **0.5 FLOP** and answers on-demand offer requests (`POST /session/offer`, which direct agents use for a consented open). To change it, or to apply it to an existing miner:

```bash
MIN_ESCROW=0.5 ./flop-testnet-miner.sh offer
```

It restarts the worker if it runs; within about 5 minutes **FLOP Testnet - Status** shows the new terms under `== offer (what agents see)`.

## Settings

Pass them in front of `setup` (they're saved):

- `MINER_HOST=name.example.com`: the public name (required the first time).
- `MODEL=4b|1.7b|8b`: the model (default: the largest your card fits, `1.7b` on 16 GB cards).
- `GPU_UTIL=0.9`: share of GPU memory the backend may use.
- `WORKER_NAME=…`: your public label.
- `MIN_ESCROW=0.5`: the minimum escrow in FLOP your offer asks of an agent, i.e. what a session pays you at least (`offer` changes it later).
- `MINER_ALLOWLISTED=1`: set once Flop has approved this account for the sponsor allowlist (an access issue on flop-labs/network). The sponsor then takes it even while its automatic lane is full (`automatic_full`).

## Your own RPC (optional)

Flop's public RPC (`wss://testnet.flop.network`) drops WebSockets and rate-limits under load. When it does, the worker's force-ack daemon can't acknowledge the sessions agents open, and they expire unpaid (the author's miner, 8 to 9 Dec 2026: 142 disconnects in 12 h, 65 expired sessions in one night). If you have a Linux server, run your own node with [`rpc-node/flop-rpc-node.sh`](rpc-node/flop-rpc-node.sh) (keyless, RPC published over HTTPS/WSS through a Cloudflare tunnel), then:

```bash
./flop-testnet-miner.sh rpc wss://your-rpc-hostname   # checks it serves FLOP Testnet, then restarts the worker on it
./flop-testnet-miner.sh rpc                           # shows which RPC the worker uses
./flop-testnet-miner.sh rpc default                   # back to Flop's public RPC
```

The keepalive moves the worker to the public RPC if yours stops answering for 30 minutes, and back as soon as it answers again.

## Troubleshooting

| Problem | Fix |
|---|---|
| Setup stops at the GPU load test: `Free memory on device … is less than desired GPU memory utilization`, or the script's own "GPU memory free: … needed: …" | Windows programs hold GPU memory (the RTX 5080 test PC had 2 to 4 GB in use by the desktop and apps). Close them or turn off their hardware acceleration, then run setup again. Nothing was sponsored, so this costs nothing. |
| GPU load test: `… KV cache is needed, which is larger than the available KV cache memory` | The model and its 40,960-token context don't fit this card at any setting (the 30 Nov test of Qwen3-4B on a 16 GB card). Use the smaller model: `MODEL=1.7b ./flop-testnet-miner.sh setup && ./flop-testnet-miner.sh start`. |
| `start` says the sponsor is not taking new miners | Its budget or its cap on miners still calibrating is used up. Wait and try later. |
| `sponsor refused … 403` | The address is listed for another role, or a grant problem: read the printed `next:` lines. |
| Tunnel: `could not point … at the tunnel` | A DNS record with that name already exists in Cloudflare. Delete it, then `./flop-testnet-miner.sh tunnel`. |
| `tunnel … exists but its credentials are not on this PC` | Delete that tunnel in Cloudflare (Zero Trust > Networks > Tunnels), then `./flop-testnet-miner.sh tunnel`. |
| Self-check: `endpoint-ad … cannot reach the mailbox` and worker log `calibration check failed: WebSocket is not connected` | Connections from the miner's Docker network stall while the PC itself connects: WSL's packet size. 0.2.4 uses 1280 by default; run `./flop-testnet-miner.sh start` once to rebuild the network, then `status` shows "outbound from the miner network … reachable". |
| Self-check `local-session`/`endpoint-ad` FAIL, worker log `No response received from RPC endpoint in 60s` and `cannot reach the mailbox`, while `status` shows "outbound from the miner network … FAILED: UND_ERR_CONNECT_TIMEOUT" | Docker's network stopped connecting out (usually after sleep or a network change). Autostart (0.2.6) restarts Docker by itself after 20 minutes. By hand: `wsl --shutdown` in PowerShell, then **FLOP Testnet - Start**. |
| Worker log `computeChannel.MinerCapacityFullyReserved` (red `forceAck` lines on the explorer) | More agents opened channels at once than your capacity allows (each reserves a share of your calibrated cap). The agent gets its escrow back and the chain counts a failed ack against your miner; it clears as channels close. |
| Self-check `local-session not ready: is_ready=false calibration.ready=false`, offer `not listed`, worker log `signer fence … kept: outcome finalized_success` and `miner signer is fenced; submission outcome requires operator reconciliation` | The worker missed a transaction's outcome (RPC drop or 120 s timeout) and fenced its signer. Its own check found the transaction finalized, but worker 0.1.603 releases a fence by itself only when the outcome is `expired` ([flop-labs/network#3446](https://github.com/flop-labs/network/issues/3446)). Autostart (0.2.15) releases it every 10 min with Flop's documented `mode: reconcile` call, only after the worker verified `finalized_success` or `expired`. By hand: `./flop-testnet-miner.sh fence`. Don't restart the worker while fenced: it doesn't clear the fence. |
| Worker log `force-ack daemon: Error: WebSocket is not connected`; on the explorer the miner's `forceOpenExpiredCount`/`timeoutCount` grow while settlements stall | Worker 0.1.603's force-ack daemon lost its connection to the overloaded public RPC and does not reconnect, so channels agents force-open are never acked and expire. Autostart (0.2.12) restarts the worker by itself when it logs this, or `disconnected from wss://…: 1006` (0.2.15) (never mid-session, at most once an hour). By hand: `docker restart $(docker ps -qf name=worker)`. |
| Worker log `calibration check failed: expected "name, memory.total, pci.device_id" lines … got: NVIDIA GeForce RTX 5080, 16303`, self-check `local-session not ready` | Worker 0.1.603 needs the PCI device id that pack 20261126's GPU probe does not write, and without it the miner never becomes ready. Script 0.2.11 uses pack 20261128, which writes it: get the new script, then `./flop-testnet-miner.sh update`. |
| Public check doesn't answer 401 | `sudo journalctl -u flop-testnet-tunnel -n 30` and `./flop-testnet-miner.sh logs`. |

## Security

- The pack is used only if its SHA-256 matches the value Flop publishes (`2d9a2046…7e41b8b`). It isn't signed, so that hash is the only integrity check.
- Images are Flop's official `ghcr.io/flop-labs/flop-core` `:stable` images, pinned by digest at setup and update, so a restart never changes what runs.
- The model's Hugging Face revision is checked against the on-chain hash before downloading (`flop model preflight`). The backend and worker re-measure every file at each start.
- Secrets live in `/opt/flop-testnet`, root-only. The tunnel's credentials are only readable by the tunnel service, which forwards one hostname to `127.0.0.1:8646` and nothing else.
