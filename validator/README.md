# FLOP Testnet validator: host check kit

`flop-validator-observer.sh` produces what Flop asks for before confirming a Testnet validator seat, in one run on the dedicated server:

1. Host facts: provider and data centre, `lscpu`, `free -g`, `df -h` of the data volume.
2. A keyless observer on the pinned image `node-testnet:v0.1.577@sha256:b0cbb628…` (node `1.1.0-4dd8afa11b2`), plus the genesis hash, the public P2P multiaddress, and two finalized (height, hash) pairs, one before and one after a restart. Each pair is checked against the public RPC.

The script never creates session keys, wallets or stake, and never runs `flop validator join`. Flop confirms the seat first, then you join.

## 1. The host

Flop's minimum: a dedicated bare-metal server (no shared VPS, no network disks) with 8+ physical cores, 32 GB RAM (64 GB recommended), at least **1.8 TB of usable local NVMe/SSD**, 1 Gbps and a fixed public IPv4.

Mind TB and TiB. A 1.92 TB disk shows as `1.7T` in `df -h`, which is borderline. Two 1.92 TB disks in RAID 0 give `3.5T`, comfortably above the minimum. A testnet node can resync, so RAID 0's lack of redundancy is acceptable.

The author's host (Dec 2026) is a Hetzner server-auction machine, billed by the hour with no setup fee:
- Intel i5-13500, 14 cores, 64 GB
- 2 × 1.92 TB NVMe
- Falkenstein, about €0.43/h with Swiss VAT

Order it with the **Rescue system**, then install Ubuntu 24.04 on RAID 0 from the rescue shell:

```bash
ls /root/images/ | grep -i noble          # e.g. Ubuntu-2404-noble-amd64-base.tar.zst (the extension matters)
installimage -a -n flop-validator -r yes -l 0 \
  -d nvme0n1,nvme1n1 -p /boot/efi:esp:256M,/boot:ext3:1024M,swap:swap:8G,/:ext4:all \
  -i /root/images/Ubuntu-2404-noble-amd64-base.tar.zst
reboot
```

On UEFI machines `installimage` cancels without the `/boot/efi` ESP partition; `cat /root/debug.txt` shows why if it stops.

After the reboot, `df -h /` must show about `3.5T` on `/dev/md…`. The root password stays the rescue password. If the server already runs an OS: Robot → server → **Rescue** → activate Linux 64-bit, then `reboot` it and log in with the new rescue password.

## 2. Run the kit (on the server, as root)

```bash
curl -fsSLo flop-validator-observer.sh https://raw.githubusercontent.com/Makabeez/flop-pc-miner/main/validator/flop-validator-observer.sh
bash flop-validator-observer.sh all
```

`all` does the following:
- Installs Docker 28+ from Docker's repository, plus jq, nc and ufw.
- Opens only SSH and TCP 30333 inbound.
- Checks the host against the minimums.
- Downloads the chain spec and checks its SHA-256 (`485ecb44…`).
- Starts the pinned observer, with its RPC on 127.0.0.1 only.
- Waits for sync and records pair A, restarts the node on the same data volume, then records pair B and checks the peer ID didn't change.

It then asks for the provider and data centre (e.g. `Hetzner, Falkenstein FSN1-DC13, Germany`) and prints the reply.

If the chain spec can't be found automatically, download `flop_testnet-918abd58fb16306b.raw.json` from the "FLOP Testnet v0.1.0-early.1" entry on https://github.com/flop-labs/network/releases to `/opt/flop-validator/chain.raw.json`, or rerun with `SPEC_URL=<asset link>`.

## 3. Test the port from another network, then post

From a PC on another network (PowerShell):

```powershell
Test-NetConnection <IP> -Port 30333
```

If it shows `TcpTestSucceeded : True`, add the result to the reply:

```bash
REACH="Test-NetConnection from a home connection: TcpTestSucceeded True" bash flop-validator-observer.sh reply
```

Then post the reply (also saved at `/opt/flop-validator/reply.md`) on your application issue in flop-labs/network.

## Other commands

| Command | What it does |
|---|---|
| `status` | Container state, peers, local vs public finalized head |
| `check` | Host facts against the minimums |
| `evidence` | Repeat the sync, restart and pairs run |
| `reply` | Print the reply again |
| `stop` | Remove the observer before the real join (the data volume is kept) |

## After Flop confirms the seat

What worked for the author's seat (#854, Dec 2026), following the bundle's `JOIN.md` (`validator-public-testnet-0.5.0-testnet.4`):

1. `bash flop-validator-observer.sh stop`: the join uses the same ports. Open TCP 7001 too (`ufw allow 7001/tcp`): the DA endpoint must answer from outside.
2. Use **CLI 0.11.1 or newer**. Runtime 1014049 (7 Dec 2026) needs it, and 0.11.0 can stop after sponsorship without setting the session keys. Install it under its own prefix and run the join in the background:
   ```bash
   p="$HOME/.local/share/flop-cli/0.11.1"
   npm install --prefix "$p" @flop-labs/cli@0.11.1
   "$p/node_modules/.bin/flop" validator join --network testnet --bundle <extracted dir> \
     --public-ip <IP> --application flop-labs/network#<issue> --background
   ```
   An older join already running: `systemctl --user disable --now <its unit>`, install 0.11.1, rerun the same command. It keeps the account, keys and receipts.
3. Wait for `awaiting_funding` (`jq -r .phase .join-status.json`), then post the validator address, the new peer ID and the P2P multiaddress on your issue.
4. **Never fund or register the account yourself**: a self-funded `validators.register` locks it out of the sponsored path. When Flop approves, run the bundled `sponsor-request.mjs` with `-e DRY_RUN=1` first, then once without it. If it is refused, don't retry; post the output.
5. The join then sets the session keys, announces the DA endpoint and reaches `ready_for_promotion` within minutes. Post `jq '{phase, failedStep, errorClass}' .join-status.json`. Promotion into the active set follows in batches.
6. Back up `account.json`, `.env`, `.join-request.json`, `.validator-join.json`, the volume's `node_key.dat` and `chains/flop_testnet/keystore` (encrypted, off the server). Then `docker volume rm flop-testnet-data`.

## Stall watchdog (optional)

Node v0.1.577 (bundle `0.5.0-testnet.4`) can stop importing blocks while the process stays up and keeps its peers ([flop-labs/network#2826](https://github.com/flop-labs/network/issues/2826)); only a `docker restart` of the node container clears it. The author's seat sat 47 hours at #1,173,358 from 9 Dec 2026, unnoticed, after a burst of reorgs left it holding finality proofs for blocks it didn't have (`Aleph proof target … is unavailable`).

[`flop-validator-watchdog.sh`](flop-validator-watchdog.sh) checks every 5 minutes against a synced reference node on the same host (default `http://127.0.0.1:9945`, the [own RPC node](../rpc-node/flop-rpc-node.sh)). It restarts the node container only when the validator is more than 300 blocks under the reference head **and** its best block hasn't moved for 15 minutes **and** the container has been up 20 minutes **and** the last restart is an hour ago. A chain-wide halt or a down reference node never triggers it, and it touches nothing but `docker restart` of that one container.

```bash
curl -fsSLo flop-validator-watchdog.sh https://raw.githubusercontent.com/Makabeez/flop-pc-miner/main/validator/flop-validator-watchdog.sh
sudo bash flop-validator-watchdog.sh install     # systemd timer, every 5 min
flop-validator-watchdog.sh status                # last round and recent restarts
```

Thresholds: `REF_RPC`, `BEHIND`, `STUCK_MIN`, `GRACE_MIN`, `COOLDOWN_MIN` (set them on the `install` line). Actions go to `/var/log/flop-validator-watchdog.log`.

Upgrading the node image is a separate question: CLI 0.11.2 says new validators use bundle `0.5.0-testnet.5` (node v0.1.673) while existing validator directories keep their original pins.
