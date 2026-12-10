#!/usr/bin/env bash
# flop-testnet-miner.sh — FLOP Testnet GPU miner on a Windows PC, in the same WSL2 distro "flop-miner" as
# flop-miner.sh (run `./flop-miner.sh prereqs` there first). https://github.com/Makabeez/flop-pc-miner (MIT)
#
# It runs Flop's official Testnet miner pack unchanged and adds what a home PC needs:
#   - a model that fits the card: the pack's default Qwen3-8B needs a 24 GB GPU; MODEL=1.7b (default on cards
#     under ~18.8 GB, so every 16 GB card) serves Qwen3-1.7B, MODEL=4b needs ~18.8 GB, MODEL=8b is the pack's own choice;
#   - a named Cloudflare tunnel on your own hostname (Testnet refuses quick tunnels: the gateway loses a
#     miner whose address changes), so no open ports and no inbound traffic to your network;
#   - a GPU load test before any sponsorship, and sponsorship only while the sponsor reports "open",
#     because an automatically sponsored miner that does not calibrate within 12 h loses its stake.
#
# Trust model:
#   - Pack: https://flop.network/releases/cli/<pack>, accepted only if its SHA-256 equals PACK_SHA256
#     below (the value Flop publishes in docs.flop.network/docs/run-miner; the pack is not signed).
#   - Images: ghcr.io/flop-labs/flop-core/{cli,miner-worker,miner-vllm-toploc}:stable, pinned by digest at
#     setup/update so a restart never silently changes what runs.
#   - Model: Hugging Face revision checked against the on-chain hash with `flop model preflight` before the
#     download; the backend and worker re-measure every file against the chain at each start.
#   - Secrets (miner seed, session seed, audit key, tokens) stay in /opt/flop-testnet, root-only.
#
#   ./flop-testnet-miner.sh setup     once: pack, account, images, model, GPU load test, tunnel
#   ./flop-testnet-miner.sh tunnel    (re)create the named tunnel for MINER_HOST (setup runs it the first time)
#   ./flop-testnet-miner.sh start     sponsor if needed (only when the sponsor is open), then start mining
#   ./flop-testnet-miner.sh status    registration, stake, calibration, sponsor, tunnel, Flop's self-check
#   ./flop-testnet-miner.sh logs      follow the worker log (Ctrl+C leaves the log; mining continues)
#   ./flop-testnet-miner.sh down      stop worker, backend and tunnel
#   ./flop-testnet-miner.sh update    newest official :stable images, decode policy re-check, restart
#   ./flop-testnet-miner.sh retire    deregister on chain (sponsored stake returns to the sponsor)
#   ./flop-testnet-miner.sh keepalive runs forever (the "FLOP Testnet Autostart" Windows task starts it): every
#                                     10 min it starts the miner if it is down, and the first time only once the
#                                     sponsor is open. `down` pauses it, `start` resumes it. Log: /opt/flop-testnet/keepalive.log
#   ./flop-testnet-miner.sh backup    encrypted copy of the miner's secrets (passphrase), to keep off this PC
#   ./flop-testnet-miner.sh offer     set the minimum an agent pays per session (MIN_ESCROW, default 0.5 FLOP) and
#                                     answer on-demand offer requests; restarts the worker if it runs
#   ./flop-testnet-miner.sh rpc [wss://… | default]  use your own RPC node (rpc-node/flop-rpc-node.sh) instead
#                                     of Flop's public one, or go back to it; no argument shows the current one
#   ./flop-testnet-miner.sh fence     show the worker's signer fence; release it when the worker has verified the
#                                     fenced transaction finalized (keepalive does this by itself every 10 min)
#   ./flop-testnet-miner.sh version
#
# Settings (environment, saved at setup): MINER_HOST=flop-miner.example.com (public name on a domain in your
# Cloudflare account, required the first time), MODEL=4b|1.7b|8b, WORKER_NAME=<public label>, GPU_UTIL=0.9,
# MINER_ALLOWLISTED=1 once Flop has put this account on the sponsor allowlist (sponsors past `automatic_full`).
# MIN_ESCROW=0.5: the minimum escrow (FLOP) your standing offer asks of an agent; the session's pay.
# Test FLOP has no value; scoring starts at a block Flop has not announced yet. The devnet miner and this
# one share the GPU: `start` stops the devnet stack first.
set -euo pipefail

VERSION=0.2.15
T=/opt/flop-testnet
PACK_NAME=flop-miner-pack-testnet-20261128
PACK_URL=https://flop.network/releases/cli/miner-pack-testnet-20261128/$PACK_NAME.tar.gz
PACK_SHA256=c9e65333869be734290b843a5acf59392472e367da64516fbec5db9ae4120a68
GENESIS=0x918abd58fb16306b30ef3886514cfaebffecb4de43e82b6f8ec4795c43cfd800
RPC_PUBLIC=wss://testnet.flop.network
# Your own RPC node (wss://, e.g. rpc-node/flop-rpc-node.sh) replaces the public one once `rpc <url>` saved it in
# $T/rpc.url. The keepalive falls back to the public RPC when it stops answering, and back when it answers again.
# ($T is root-only, hence sudo; resolved just before a command runs, so `version` never asks for a password.)
rpc_configured() { local u; u=$(sudo cat "$T/rpc.url" 2>/dev/null | head -n 1 || true); if [[ "$u" == wss://* ]]; then echo "$u"; else echo "$RPC_PUBLIC"; fi; }
RPC=$RPC_PUBLIC
FAUCET=https://faucet.flop.network
GATEWAY=https://gateway.testnet.flop.network
EXPLORER=https://testnet.flopscan.io
PORT=8646                       # loopback session port; 8645 stays free for the devnet miner
WORKER_FLOOR=0.1.520            # Flop (27 Nov): older workers get a late first calibration claim refused
TUNNEL_UNIT=flop-testnet-tunnel
TUNNEL_DIR=/etc/flop-testnet-tunnel
# Packet size of the miner's Docker network. WSL's eth0 often reports 1500 while the real path is smaller;
# from containers, TLS/WebSocket connections then stall (mailbox timeouts, "WebSocket is not connected")
# even though the host connects fine. 1280 (the IPv6 minimum) works everywhere; override with NET_MTU=.
MINER_MTU=${NET_MTU:-1280}
POLICY_FAIL="could not confirm the decode policy on chain. If the lines above say 'disconnected ... 1006' or 'Too many connections', Flop's public RPC is overloaded: nothing was changed, try again in a while. Otherwise the chain no longer allowlists a published policy for this model."

die()  { echo "error: $*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }

# Models registered and Verified on Testnet with an allowlisted decode policy (checked 26 Nov 2026).
# REV: the Hugging Face commit whose files reproduce HASH (`flop model preflight` confirmed all three).
# FLOOR: GPU memory in MiB as nvidia-smi reports it. Qwen3-8B's 23,774 is Flop's figure (weights + KV cache for
# one full 40,960-token context, / 0.9), not tested here. That rule leaves out vLLM's working memory: on 30 Nov
# 2026 an RTX 5080 measured Qwen3-4B at 11,172 MiB for weights plus working memory and 5,755 MiB (5.62 GiB) of KV
# cache for 40,960 tokens, so 16,927 MiB of budget, which at 0.9 is a card of 18,808 MiB: no 16 GB card fits it.
# UTIL: default GPU_MEMORY_UTILIZATION. vLLM wants that share of the whole card free at start, so a small
# model asks for less (Qwen3-1.7B: 0.65 = ~10.6 GB, room for its ~9.4 GB) and leaves the rest to Windows.
model_pins() {
  case "$1" in
    4b)   M_NAME=Qwen/Qwen3-4B   M_SLUG=qwen/qwen3-4b   M_DIR=qwen3-4b
          M_HASH=0xf2a08aee12ffc0695999ece482a09fc85dd3d6abed479ea7445533f42cc4da21
          M_REV=1cfa9a7208912126459214e8b04321603b3df60c M_FLOOR=18808 M_UTIL=0.9 ;;
    1.7b) M_NAME=Qwen/Qwen3-1.7B M_SLUG=qwen/qwen3-1.7b M_DIR=qwen3-1.7b
          M_HASH=0x263622e42364eb7f21c7442027822c67cb37bb424232eff0803a0e9394e7d087
          M_REV=70d244cc86ccca08cf5af4e1e306ecf908b1ad5e M_FLOOR=9301 M_UTIL=0.65 ;;
    8b)   M_NAME=Qwen/Qwen3-8B   M_SLUG=qwen/qwen3-8b   M_DIR=qwen3-8b
          M_HASH=0x2dc476dabd39fb86d216e04f3c50313a22fa9e5bfa65f8e236557c30ddfaba55
          M_REV=b968826d9c46dd6066d109eabc6255188de91218 M_FLOOR=23774 M_UTIL=0.9 ;;
    *) die "MODEL must be 4b, 1.7b or 8b (got: $1)" ;;
  esac
}

: "${USER:=$(id -un)}"
[ "${WSL_DISTRO_NAME:-}" = flop-miner ] || [ "${ALLOW_ANY_HOST:-0}" = 1 ] \
  || die "run this inside the flop-miner WSL distro (this is: ${WSL_DISTRO_NAME:-not WSL})"

# --- helpers (the env file and every secret are root-owned, so reads and writes go through sudo) -------
envget() { sudo sed -n "s/^$1=//p" "$T/miner.env" 2>/dev/null | tail -n 1; }
envset() {
  [[ "$2" != *'|'* && "$2" != *'&'* && "$2" != *$'\n'* ]] || die "unexpected characters in $1"
  if sudo grep -q "^$1=" "$T/miner.env"; then sudo sed -i "s|^$1=.*|$1=$2|" "$T/miner.env"
  else echo "$1=$2" | sudo tee -a "$T/miner.env" >/dev/null; fi
}
compose() {
  sudo docker compose --project-directory "$T" --env-file "$T/miner.env" \
    -f "$T/docker-compose.miner.yml" -f "$T/docker-compose.backend.yml" -f "$T/docker-compose.wsl.yml" "$@"
}
cli() { sudo timeout 90 docker run --rm --network host "$(envget FLOP_CLI)" --network testnet --rpc "$RPC" "$@" 2>/dev/null; }
pack() {   # run one of the pack's own scripts as root from the (root-only) pack folder, with this miner's settings
  sudo env FLOP_NETWORK=testnet FLOP_RPC="$RPC" FLOP_CLI="$(envget FLOP_CLI)" MINER_SIGNER_FILE="$T/signer" \
    bash -c 'cd "$1" && shift && exec "$@"' pack "$T" "$@"
}
address() { sudo test -s "$T/address" || die "no miner account yet: run ./flop-testnet-miner.sh setup"; sudo cat "$T/address"; }
need_docker() {
  command -v docker >/dev/null || die "Docker is not installed in this distro: run ./flop-miner.sh prereqs first"
  sudo docker info >/dev/null 2>&1 || die "Docker is not running: sudo systemctl start docker"
}
gpu_mib() {
  local smi; smi=$(command -v nvidia-smi || echo /usr/lib/wsl/lib/nvidia-smi)
  "$smi" --query-gpu=memory.total --format=csv,noheader,nounits 2>/dev/null | head -n 1 | tr -dc 0-9
}
gpu_free_mib() {
  local smi; smi=$(command -v nvidia-smi || echo /usr/lib/wsl/lib/nvidia-smi)
  "$smi" --query-gpu=memory.free --format=csv,noheader,nounits 2>/dev/null | head -n 1 | tr -dc 0-9
}
# vLLM refuses to start unless free GPU memory >= GPU_MEMORY_UTILIZATION x total. Wait up to 60 s (a stopped
# container takes a few seconds to release its memory), then explain what is holding the rest.
gpu_room() {
  local util total need free
  util=$(envget GPU_MEMORY_UTILIZATION); total=$(gpu_mib)
  need=$(awk -v u="${util:-0.9}" -v t="$total" 'BEGIN { printf "%d", u * t + 0.999 }')
  for _ in $(seq 1 12); do free=$(gpu_free_mib); [ "${free:-0}" -ge "$need" ] && break; sleep 5; done
  echo "  GPU memory free: ${free:-?} MiB, needed: $need MiB ($util x $total)"
  [ "${free:-0}" -ge "$need" ] && return 0
  echo "  Something else holds $(( total - ${free:-0} )) MiB of GPU memory: the devnet miner if it runs, or Windows programs"
  echo "  (browsers, Discord, Steam, games, overlays; nvidia-smi in PowerShell lists them). Close them, or turn off their"
  echo "  hardware acceleration, and run this again."
  [ "$(envget FLOP_PC_MODEL)" = 1.7b ] || echo "  Or use the smaller model, which leaves ~5 GB to Windows: MODEL=1.7b"
  return 1
}
backend_ready() {
  compose exec -T backend python3 -c 'import os, urllib.request as u; u.urlopen(u.Request("http://127.0.0.1:8000/health", headers={"Authorization": "Bearer " + os.environ["INFERENCE_API_KEY"]}), timeout=5)' >/dev/null 2>&1
}
# Prints yes, no, or unknown (chain unreachable). A "yes" is remembered in $T/.registered, so a slow or
# overloaded RPC never makes a registered miner look new (and never sends it back to the sponsor).
registration() {
  local r; r=$(cli miner status "$(address)" --json | jq -r 'if .registered == true then "yes" elif .registered == false then "no" else "unknown" end' 2>/dev/null)
  case "$r" in
    yes) sudo touch "$T/.registered"; echo yes ;;
    no) echo no ;;
    *) if sudo test -f "$T/.registered"; then echo yes-cached; else echo unknown; fi ;;
  esac
}
sponsor_state() {   # prints "<status> <spendable FLOP> <uncalibrated>/<max>"
  curl -fsS --proto '=https' -m 20 "$FAUCET/limits" \
    | jq -r '.sponsor.miner | "\(.status) \(.spendableFlop) \(.automatic.uncalibrated // "?")/\(.automatic.max // "?")"' 2>/dev/null \
    || echo "unreachable - -"
}
rpc_genesis() {   # block zero as served by RPC $1 (wss://…, asked over https), empty if it does not answer
  curl -fsS --proto '=https' -m 20 -H 'Content-Type: application/json' \
    -d '{"id":1,"jsonrpc":"2.0","method":"chain_getBlockHash","params":[0]}' "${1/wss:/https:}" 2>/dev/null \
    | jq -r '.result // empty' 2>/dev/null || true
}
# Refuse to sign anything unless the RPC serves FLOP Testnet's block zero.
check_genesis() {
  # The public RPC rate-limits bursts (HTTP 429): retry a few times before calling it a wrong network.
  local g="" i
  for i in 1 2 3 4 5 6; do
    g=$(rpc_genesis "$RPC")
    [ -n "$g" ] && break
    if [ "$RPC" != "$RPC_PUBLIC" ] && [ "$i" -ge 3 ]; then
      echo "  your RPC $RPC does not answer: using the public RPC for now (the keepalive switches back when it answers)"
      RPC=$RPC_PUBLIC; sudo test -f "$T/miner.env" && envset FLOP_RPC "$RPC"; continue
    fi
    [ "$i" -lt 6 ] && { echo "  the RPC did not answer (busy or rate-limited), retrying in 20 s ($i/5)"; sleep 20; }
  done
  [ -n "$g" ] || die "$RPC did not answer after 6 tries (busy or rate-limited); nothing was changed, try again later"
  [ "$g" = "$GENESIS" ] || die "$RPC serves genesis $g, not FLOP Testnet's $GENESIS"
}
public_code() { curl -s -o /dev/null -m 20 -w '%{http_code}' "https://$(envget SESSION_PUBLIC_HOST)/session/info" || true; }
img_label() { sudo docker image inspect --format "{{index .Config.Labels \"org.opencontainers.image.version\"}}" "$1" 2>/dev/null || true; }
# Write stdin to a new root-only file: created empty with mode 600 first, so the secret is never readable.
new_secret() { sudo install -o root -g root -m 600 /dev/null "$1" && sudo tee "$1" >/dev/null; }
ver_ge() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$2" ]; }
# Pull an official :stable image and print it pinned by the digest the registry served.
pin_stable() {
  local ref="ghcr.io/flop-labs/flop-core/$1:stable" pinned
  sudo docker pull -q "$ref" >/dev/null || die "cannot pull $ref"
  pinned=$(sudo docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$ref" \
           | grep "^ghcr.io/flop-labs/flop-core/$1@sha256:" | head -n 1)
  [[ "$pinned" =~ ^ghcr\.io/flop-labs/flop-core/[a-z-]+@sha256:[0-9a-f]{64}$ ]] || die "no digest for $ref"
  echo "$pinned"
}
devnet_running() { sudo docker ps --format '{{.Names}}' | grep -E '^flop-miner-(worker|backend)-1$' || true; }
stop_devnet() {
  [ -n "$(devnet_running)" ] || return 0
  echo "  stopping the devnet miner (it shares the GPU): ./flop-miner.sh up starts it again"
  sudo docker stop -t 30 flop-miner-worker-1 flop-miner-backend-1 >/dev/null 2>&1 || true
  sudo systemctl stop flop-tunnel 2>/dev/null || true
  sleep 10
  if [ -n "$(devnet_running)" ]; then
    die "the devnet miner is running again right after it was stopped ($(devnet_running | tr '\n' ' ')). Something restarts it: a Windows scheduled task or an open \"FLOP Miner - Start\" window. Stop that first."
  fi
}

write_wsl_override() {
  # WSL's own link can be smaller than Docker's default 1500-byte packets (1280 on the test PC); without
  # matching it, TLS/WebSocket connections from the miner network stall and drop (websocket 1006).
  sudo tee "$T/docker-compose.wsl.yml" >/dev/null <<'EOF'
# Added by flop-testnet-miner.sh: match the miner network's packet size to WSL's link.
networks:
  default:
    driver_opts:
      com.docker.network.driver.mtu: "${NET_MTU:-1280}"
EOF
}

# --- setup --------------------------------------------------------------------------------------------
# Flop's miner pack (compose files, sponsor and decode-policy scripts). Unpacked over $T; miner.env and the keys
# are not in it, so a newer pack keeps the account and settings.
fetch_pack() {
  step "official Testnet miner pack (SHA-256 checked)"
  sudo install -d -o root -g root -m 700 "$T"
  if ! sudo test -f "$T/.pack-$PACK_SHA256"; then
    local tmp; tmp=$(mktemp -d)
    curl -fsSL --proto '=https' -o "$tmp/pack.tar.gz" "$PACK_URL" || { rm -rf "$tmp"; die "cannot download $PACK_URL"; }
    [ "$(sha256sum < "$tmp/pack.tar.gz" | cut -d' ' -f1)" = "$PACK_SHA256" ] \
      || { rm -rf "$tmp"; die "pack SHA-256 mismatch: refusing to use it"; }
    sudo tar -xzf "$tmp/pack.tar.gz" -C "$T" --strip-components=1 --no-same-owner
    rm -rf "$tmp"
    sudo find "$T" -maxdepth 1 -name '.pack-*' -delete
    sudo touch "$T/.pack-$PACK_SHA256"
    echo "  $PACK_NAME: SHA-256 matches, unpacked to $T"
  else
    echo "  $PACK_NAME already unpacked"
  fi
  write_wsl_override
}

cmd_setup() {
  local model host
  sudo apt-get install -y -qq jq curl openssl ca-certificates >/dev/null 2>&1 || true
  [ -d "$T" ] && sudo test -f "$T/miner.env" && model=$(envget FLOP_PC_MODEL) || model=""
  local prev=$model
  # Default: the largest model the card fits (Qwen3-4B from ~18.8 GB, else Qwen3-1.7B).
  [ -z "${MODEL:-}${model}" ] && { model_pins 4b; [ "$(gpu_mib || echo 0)" -ge "$M_FLOOR" ] 2>/dev/null && model=4b || model=1.7b; }
  model=${MODEL:-$model}; model_pins "$model"
  # Setup rewrites miner.env before the GPU test; on a live miner a failed test would leave settings it cannot
  # restart with. So a model change needs the miner stopped first (its GPU memory is needed for the test anyway).
  if [ -n "$prev" ] && [ "$prev" != "$model" ] && compose ps --status running --services 2>/dev/null | grep -qxE 'worker|backend'; then
    die "the miner is running $prev. Stop it first (FLOP Testnet - Stop, or ./flop-testnet-miner.sh down), then run MODEL=$model ./flop-testnet-miner.sh setup again"
  fi
  host=${MINER_HOST:-$(sudo test -f "$T/miner.env" && envget SESSION_PUBLIC_HOST || true)}
  [[ "$host" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] \
    || die "set MINER_HOST to the public name for this miner, on a domain in your Cloudflare account, e.g. MINER_HOST=flop-miner.example.com ./flop-testnet-miner.sh setup"

  check_genesis
  step "GPU memory for $M_NAME"
  local mib; mib=$(gpu_mib)
  [ -n "$mib" ] || die "nvidia-smi does not see a GPU from WSL"
  echo "  GPU reports $mib MiB; $M_NAME needs at least $M_FLOOR MiB"
  if [ "$mib" -lt "$M_FLOOR" ]; then
    [ "$model" = 8b ] && die "this GPU is too small for Qwen3-8B: use MODEL=4b (cards of ~18.8 GB and up) or MODEL=1.7b"
    [ "$model" = 4b ] && die "this GPU is too small for Qwen3-4B (it needs $M_FLOOR MiB: weights, vLLM's working memory and a full 40,960-token context): use MODEL=1.7b"
    die "this GPU is too small for $M_NAME"
  fi

  fetch_pack

  step "images (official :stable, pinned by digest)"
  local cli_img worker_img backend_img v
  cli_img=$(pin_stable cli); worker_img=$(pin_stable miner-worker)
  echo "  cli $(img_label "$cli_img"), worker $(img_label "$worker_img"); backend next (about 23 GB the first time)"
  backend_img=$(pin_stable miner-vllm-toploc)
  v=$(img_label "$worker_img"); ver_ge "${v:-0}" "$WORKER_FLOOR" || die "worker $v is below the Testnet floor $WORKER_FLOOR"
  echo "  backend $(img_label "$backend_img")"

  step "settings in $T/miner.env"
  sudo test -f "$T/miner.env" || sudo install -o root -g root -m 600 "$T/miner.env.example" "$T/miner.env"
  envset FLOP_CLI "$cli_img"; envset FLOP_WORKER_IMAGE "$worker_img"; envset FLOP_BACKEND_IMAGE "$backend_img"
  envset COMPOSE_PROJECT_NAME flop-testnet
  envset FLOP_RPC "$RPC"; envset FLOP_NETWORK testnet
  envset WORKER_NAME "${WORKER_NAME:-$(envget WORKER_NAME | sed 's/^testnet-miner$/flop-pc-miner/')}"
  envset MINER_SIGNER_FILE "$T/signer"
  envset MINER_ENCLAVE_KEY_FILE "$T/session-keys/enclave.seed"
  envset SESSION_AUDIT_EVIDENCE_KEY_FILE "$T/audit-keys/evidence.key"
  envset FLOP_PC_MODEL "$model"
  [ -n "${MINER_ALLOWLISTED:-}" ] && envset SPONSOR_ALLOWLISTED "$MINER_ALLOWLISTED"
  envset MODEL_NAME "$M_NAME"; envset OPENROUTER_MODEL_SLUG "$M_SLUG"; envset MODEL_HASH "$M_HASH"
  envset MODEL_CHECKPOINT_DIR "$T/models/$M_DIR"
  envset MODEL_PRECISION BF16; envset TOPLOC_PRECISION bf16
  envset SESSION_BIND_IP 127.0.0.1; envset SESSION_HOST_PORT "$PORT"
  envset SESSION_PUBLIC_HOST "$host"
  envset GPU_MEMORY_UTILIZATION "${GPU_UTIL:-$M_UTIL}"
  envset NET_MTU "$MINER_MTU"
  # Offer terms: the pack's default minimum escrow is its BasePerTurn+1 floor (~0.00000002 FLOP), so an agent can
  # open and settle a session for next to nothing. MIN_ESCROW sets what a session pays at least (see cmd_offer).
  [ -n "$(envget SESSION_OFFER_MIN_ESCROW_FLOP)" ] && [ -z "${MIN_ESCROW:-}" ] || envset SESSION_OFFER_MIN_ESCROW_FLOP "$(min_escrow)"
  envset SESSION_OFFER_ON_DEMAND 1
  [[ "$(envget INFERENCE_API_KEY)" =~ ^[0-9a-f]{64}$ ]] || envset INFERENCE_API_KEY "$(openssl rand -hex 32)"
  [[ "$(envget SESSION_AUTH_TOKEN)" =~ ^[0-9a-f]{64}$ ]] || envset SESSION_AUTH_TOKEN "$(openssl rand -hex 32)"
  # decode-policy.sh fills these for MODEL_HASH; empty them so a model change takes the new model's policy.
  envset DECODE_POLICY ""; envset DECODE_POLICY_HASH ""
  sudo chmod 600 "$T/miner.env"

  step "miner account (new, Testnet only)"
  if ! sudo test -s "$T/signer"; then
    local key; key=$(sudo docker run --rm --network none "$cli_img" --offline keys generate --type sr25519 --name flop-testnet-miner --show-secret --json 2>/dev/null)
    jq -e '.mnemonic and .address' <<<"$key" >/dev/null || die "key generation failed"
    new_secret "$T/signer" < <(jq -r .mnemonic <<<"$key")
    jq -r .address <<<"$key" | sudo tee "$T/address" >/dev/null
    key=""
  fi
  sudo install -d -o root -g root -m 700 "$T/session-keys" "$T/audit-keys" "$T/models"
  sudo test -s "$T/session-keys/enclave.seed" || new_secret "$T/session-keys/enclave.seed" < <(openssl rand -hex 32)
  sudo test -s "$T/audit-keys/evidence.key" || new_secret "$T/audit-keys/evidence.key" < <(openssl rand -hex 32)
  sudo chown root:root "$T/signer" "$T/address" "$T/session-keys/enclave.seed" "$T/audit-keys/evidence.key"
  sudo chmod 600 "$T/signer" "$T/session-keys/enclave.seed" "$T/audit-keys/evidence.key"
  sudo chmod 644 "$T/address"
  echo "  miner address: $(address)"
  echo "  back up $T/signer, $T/session-keys/enclave.seed and $T/audit-keys/evidence.key offline; never share them"

  step "decode policy (published by Flop, checked against the chain's allowlist)"
  pack timeout 180 ./decode-policy.sh "$T/miner.env" | sed 's/^/  /' || die "$POLICY_FAIL"

  step "model $M_NAME"
  local root
  root=$(sudo docker run --rm --network host "$cli_img" model preflight --source "hf:$M_NAME" --revision "$M_REV" --json 2>/dev/null \
         | jq -r '.content_root // empty')
  [ "$root" = "$M_HASH" ] || die "Hugging Face $M_NAME@${M_REV:0:7} gives content root ${root:-?}, not the on-chain $M_HASH"
  echo "  $M_NAME@${M_REV:0:7} reproduces the on-chain hash (checked from metadata before downloading)"
  if [ -n "$(sudo ls -A "$T/models/$M_DIR" 2>/dev/null)" ] && [ "${REFETCH_MODEL:-0}" != 1 ]; then
    echo "  already downloaded; the backend and worker re-measure it against the chain at every start"
  else
    sudo rm -rf "$T/models/$M_DIR"
    echo "  downloading $M_NAME@${M_REV:0:7} (about $(( M_FLOOR > 20000 ? 16 : M_FLOOR > 10000 ? 8 : 4 )) GB)"
    pack ./fetch-model.sh "$M_NAME" "$M_REV" "$T/models/$M_DIR" >/dev/null || die "model download failed: run setup again"
    echo "  downloaded to $T/models/$M_DIR"
  fi

  compose config -q || die "the compose files did not validate"

  step "GPU load test (before any sponsorship)"
  gpu_test || die "the model did not load on this GPU (see above). Nothing was sponsored.$([ -n "$prev" ] && [ "$prev" != "$model" ] && echo " To go back: MODEL=$prev ./flop-testnet-miner.sh setup && ./flop-testnet-miner.sh start")"

  if ! sudo test -s "$TUNNEL_DIR/creds.json" || [ "$(sudo sed -n 's/^  - hostname: //p' "$TUNNEL_DIR/config.yml" 2>/dev/null)" != "$host" ]; then
    cmd_tunnel
  fi

  echo
  echo "setup done. Miner $(address), model $M_NAME, public name $host."
  echo "Next: ./flop-testnet-miner.sh start   (sponsors only while $FAUCET/limits shows the sponsor open)"
}

gpu_test() {
  sudo test -f "$T/.gpu-ok-$(envget MODEL_HASH)-$(envget GPU_MEMORY_UTILIZATION)" && { echo "  passed before for this model and setting"; return 0; }
  stop_devnet
  gpu_room || return 1
  compose up -d backend
  for _ in $(seq 1 120); do
    if backend_ready; then
      echo "  backend serves $(envget MODEL_NAME) on this GPU"
      compose logs backend 2>/dev/null | grep -iE 'KV cache|Maximum concurrency|GPU blocks' | tail -n 2 | sed 's/^/  /' || true
      compose stop backend >/dev/null
      sudo touch "$T/.gpu-ok-$(envget MODEL_HASH)-$(envget GPU_MEMORY_UTILIZATION)"
      return 0
    fi
    if compose logs --since 15m backend 2>/dev/null | grep -qiE 'out of memory|less than desired GPU memory|larger than the maximum number of tokens|No available memory for the cache|CUDA error|Traceback'; then
      compose logs --tail 25 backend; compose stop backend >/dev/null; return 1
    fi
    sleep 5
  done
  compose logs --tail 25 backend; compose stop backend >/dev/null; return 1
}

# --- named tunnel -------------------------------------------------------------------------------------
cmd_tunnel() {
  local host uuid name creds
  host=$(envget SESSION_PUBLIC_HOST); [ -n "$host" ] || die "no public name yet: MINER_HOST=... ./flop-testnet-miner.sh setup"
  step "named Cloudflare tunnel for https://$host"
  if ! command -v cloudflared >/dev/null; then
    sudo install -d -m 0755 /usr/share/keyrings
    curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg | sudo tee /usr/share/keyrings/cloudflare-main.gpg >/dev/null
    echo 'deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main' \
      | sudo tee /etc/apt/sources.list.d/cloudflared.list >/dev/null
    sudo apt-get update -qq && sudo apt-get install -y -qq cloudflared >/dev/null
  fi
  if [ ! -s "$HOME/.cloudflared/cert.pem" ]; then
    echo "  Cloudflare login: open the link below in your Windows browser, pick the domain of $host, Authorize."
    cloudflared tunnel login || die "Cloudflare login did not complete"
  fi
  name="flop-testnet-${host%%.*}"
  uuid=$(cloudflared tunnel list --output json 2>/dev/null | jq -r --arg n "$name" '.[]? | select(.name == $n) | .id' | head -n 1)
  if [ -n "$uuid" ] && [ ! -s "$HOME/.cloudflared/$uuid.json" ] && ! sudo test -s "$TUNNEL_DIR/creds.json"; then
    die "tunnel $name exists but its credentials are not on this PC: delete it in Cloudflare (Zero Trust > Networks > Tunnels) or run: cloudflared tunnel delete $name"
  fi
  if [ -z "$uuid" ]; then
    cloudflared tunnel create "$name" >/dev/null || die "cannot create tunnel $name"
    uuid=$(cloudflared tunnel list --output json | jq -r --arg n "$name" '.[] | select(.name == $n) | .id' | head -n 1)
  fi
  [[ "$uuid" =~ ^[0-9a-f-]{36}$ ]] || die "no tunnel id for $name"
  cloudflared tunnel route dns "$uuid" "$host" 2>&1 | tail -n 1 | sed 's/^/  /' \
    || die "could not point $host at the tunnel (an existing DNS record with that name? remove it in Cloudflare)"
  creds="$HOME/.cloudflared/$uuid.json"
  sudo install -d -o root -g root -m 755 "$TUNNEL_DIR"
  if [ -s "$creds" ]; then sudo install -o root -g root -m 600 "$creds" "$TUNNEL_DIR/creds.json"; shred -u "$creds" 2>/dev/null || rm -f "$creds"; fi
  sudo test -s "$TUNNEL_DIR/creds.json" || die "tunnel credentials missing"
  sudo tee "$TUNNEL_DIR/config.yml" >/dev/null <<EOF
# Written by flop-testnet-miner.sh: only $host, only to the worker's loopback session port.
tunnel: $uuid
credentials-file: /run/credentials/$TUNNEL_UNIT.service/creds.json
no-autoupdate: true
ingress:
  - hostname: $host
    service: http://127.0.0.1:$PORT
  - service: http_status:404
EOF
  sudo chmod 644 "$TUNNEL_DIR/config.yml"
  sudo tee "/etc/systemd/system/$TUNNEL_UNIT.service" >/dev/null <<EOF
[Unit]
Description=FLOP Testnet miner tunnel (https://$host -> 127.0.0.1:$PORT only)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/bin/cloudflared tunnel --config $TUNNEL_DIR/config.yml run
LoadCredential=creds.json:$TUNNEL_DIR/creds.json
Restart=always
RestartSec=5
DynamicUser=yes
StateDirectory=$TUNNEL_UNIT
Environment=HOME=/var/lib/$TUNNEL_UNIT
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
EOF
  sudo systemctl daemon-reload
  # The account certificate can create tunnels and DNS records in your zone; running needs only the
  # tunnel's own credentials. KEEP_CF_CERT=1 keeps it (needed again only to change the hostname).
  if [ "${KEEP_CF_CERT:-0}" != 1 ]; then shred -u "$HOME/.cloudflared/cert.pem" 2>/dev/null || rm -f "$HOME/.cloudflared/cert.pem"; fi
  echo "  tunnel $name ($uuid) -> https://$host, service $TUNNEL_UNIT (starts with ./flop-testnet-miner.sh start)"
}

# --- start / stop -------------------------------------------------------------------------------------
cmd_start() {
  local a st spend cap code
  sudo test -f "$T/miner.env" || die "run ./flop-testnet-miner.sh setup first"
  a=$(address)
  sudo rm -f "$T/.paused"
  sudo test -f "$T/.gpu-ok-$(envget MODEL_HASH)-$(envget GPU_MEMORY_UTILIZATION)" || die "the GPU load test has not passed for this model: run setup"
  sudo test -s "$TUNNEL_DIR/creds.json" || die "no tunnel yet: ./flop-testnet-miner.sh tunnel"

  check_genesis
  step "registration"
  local need_sponsor=0
  local reg; reg=$(registration)
  if [ "$reg" = yes ]; then echo "  $a is registered on Testnet"
  elif [ "$reg" = yes-cached ]; then echo "  $a is registered (chain slow to answer right now; using the last confirmed state)"
  elif [ "$reg" = unknown ]; then
    echo "  the chain did not answer, so registration could not be checked. Nothing was started or signed; try again in a while."
    exit 3
  else
    need_sponsor=1
    read -r st spend cap <<<"$(sponsor_state)"
    echo "  not registered yet; sponsor: $st, spendable ${spend} FLOP, automatic miners calibrating $cap"
    # "automatic_full" only closes the automatic lane: an account Flop approved for the sponsor allowlist
    # (SPONSOR_ALLOWLISTED=1 in miner.env, set by `MINER_ALLOWLISTED=1 ... setup`) is still sponsored.
    if [ "${spend:-0}" = null ] || [ "${spend%%.*}" = 0 ] \
       || { [ "$st" != open ] && ! { [ "$st" = automatic_full ] && [ "$(envget SPONSOR_ALLOWLISTED)" = 1 ]; }; }; then
      echo "  the sponsor is not taking new miners right now. Nothing was started or signed."
      echo "  Try again later (never in a loop): ./flop-testnet-miner.sh start"
      exit 3
    fi
  fi

  stop_devnet
  envset NET_MTU "$MINER_MTU"
  write_wsl_override
  local have; have=$(sudo docker network inspect flop-testnet_default -f '{{index .Options "com.docker.network.driver.mtu"}}' 2>/dev/null || true)
  if [ -n "$have" ] && [ "$have" != "$MINER_MTU" ]; then
    echo "  miner network packet size $have -> $MINER_MTU: recreating it (the containers restart)"
    compose down --remove-orphans >/dev/null 2>&1 || true
  fi
  step "decode policy re-check"
  pack timeout 180 ./decode-policy.sh "$T/miner.env" | sed 's/^/  /' || die "$POLICY_FAIL"
  compose config -q || die "the compose files did not validate"

  if [ "$need_sponsor" = 1 ]; then
    step "sponsorship (registers the miner and posts its stake; calibration must finish within 12 h)"
    local out
    if ! out=$(pack ./sponsor.sh 2>&1); then
      echo "$out" | grep -E 'sponsor refused|next:' | sed 's/^/  /'
      if ! grep -qE "^$a 409 " <<<"$out"; then
        # Remember the sponsor's own wait (retryAfterSeconds, default 1 h) so autostart doesn't ask again sooner.
        local wait; wait=$(grep -oE '"retryAfterSeconds": ?[0-9]+|wait at least [0-9]+s' <<<"$out" | grep -oE '[0-9]+' | head -n 1)
        echo "$(( $(date +%s) + ${wait:-3600} ))" | sudo tee "$T/.sponsor-retry-after" >/dev/null
        echo "  nothing was started. Read the reason above; autostart asks again after $(( ${wait:-3600} / 60 )) min."
        exit 3
      fi
      echo "  already sponsored; continuing"
    else
      echo "$out" | head -n 1 | sed 's/^/  /'
    fi
    sudo rm -f "$T/.sponsor-retry-after"; sudo touch "$T/.registered"
  fi

  step "tunnel"
  sudo systemctl restart "$TUNNEL_UNIT"
  sleep 3; systemctl is-active -q "$TUNNEL_UNIT" || die "tunnel did not start: sudo journalctl -u $TUNNEL_UNIT -n 30"
  echo "  https://$(envget SESSION_PUBLIC_HOST) -> 127.0.0.1:$PORT"

  step "backend (model on the GPU)"
  compose ps --status running --services 2>/dev/null | grep -qx backend || gpu_room || die "not enough free GPU memory (see above)"
  compose up -d backend
  for _ in $(seq 1 120); do backend_ready && break; sleep 5; done
  backend_ready || { compose logs --tail 25 backend; die "backend not ready after 10 min"; }
  echo "  backend ready"

  step "worker"
  compose up -d
  for _ in $(seq 1 60); do code=$(public_code); [ "$code" = 401 ] && break; sleep 5; done   # the model gate re-measures the checkpoint first
  compose logs --tail 60 worker 2>/dev/null | grep -E 'Signer:|model-gate|\[gpu\]|Endpoint ad|calibration|rror' | tail -n 12 | sed 's/^/  /' || true
  local signer; signer=$(compose logs worker 2>/dev/null | grep -o 'Signer: [0-9A-Za-z]*' | tail -n 1 | cut -d' ' -f2)
  if [ -n "$signer" ] && [ "$signer" != "$a" ]; then compose stop worker; die "worker signed as $signer, not $a; stopped it"; fi
  if [ "$code" = 401 ]; then echo "  public endpoint answers 401 without the token, as it should"
  else echo "  warning: https://$(envget SESSION_PUBLIC_HOST)/session/info answered ${code:-nothing} (expected 401): ./flop-testnet-miner.sh status"; fi
  echo
  echo "mining on Testnet. Calibration (64 jobs, at least 600 blocks) runs by itself: keep the PC on until"
  echo "./flop-testnet-miner.sh status shows an accepted calibration. Explorer: $EXPLORER/account/$a"
}

cmd_down() {
  sudo test -d "$T" && sudo touch "$T/.paused"   # keeps the autostart task from starting it again
  compose stop worker backend 2>/dev/null || true
  sudo systemctl stop "$TUNNEL_UNIT" 2>/dev/null || true
  echo "stopped (autostart paused). Start again: ./flop-testnet-miner.sh start"
}

# Can the miner's Docker network reach a URL? Prints "reachable (HTTP n)" or "FAILED: <reason>".
net_probe() {
  sudo timeout 60 docker run --rm --network flop-testnet_default --entrypoint node "$(envget FLOP_CLI)" -e "fetch(process.argv[1],{signal:AbortSignal.timeout(30000)}).then(r=>console.log('reachable (HTTP '+r.status+')')).catch(e=>console.log('FAILED: '+((e.cause&&e.cause.code)||e.name)))" "$1" 2>/dev/null || echo 'FAILED: test could not run'
}
host_reaches() { curl -s -o /dev/null -m 30 "$1"; }   # the same URL from the distro itself (any HTTP answer counts)

running() {   # up, and on the intended packet size (otherwise keepalive's start rebuilds the network)
  compose ps --status running --services 2>/dev/null | grep -qx worker && systemctl is-active -q "$TUNNEL_UNIT" \
    && [ "$(sudo docker network inspect flop-testnet_default -f '{{index .Options "com.docker.network.driver.mtu"}}' 2>/dev/null)" = "$MINER_MTU" ]
}

# Long-running loop for the Windows "FLOP Testnet Autostart" task (it also keeps WSL, and so Docker, alive).
# Every 10 min: nothing if paused or running; otherwise `start`, which sponsors the first time only while the
# sponsor is open and refuses (exit 3) otherwise. Runs as root (wsl -u root), so sudo never asks for a password.
# Signer fence (worker 0.1.603+, Flop's docs/miner-signer-fence-recovery.md). When the worker does not see a
# transaction's outcome in time (an RPC drop, a 120 s timeout) it fences its signer: no offers, no sessions. Its
# 60 s background check releases the fence by itself only for outcome `expired`; for `finalized_success` it keeps
# it until the operator POSTs mode `reconcile` (flop-labs/network#3446, #2720; 10 Dec 2026: 21:35 -> offline).
# fence_check prints one line: "clear", "released <outcome>", "kept <outcome>" or "error <why>". With "release" it
# reconciles, and only when the worker itself already verified finalized_success or expired: the endpoint
# re-verifies on chain before releasing. Runs inside the worker; its bearer token never leaves the container.
FENCE_JS='
const base = `http://127.0.0.1:${process.env.SESSION_PORT || "8645"}`;
const headers = { Authorization: `Bearer ${process.env.SESSION_AUTH_TOKEN}`, "Content-Type": "application/json" };
const url = `${base}/internal/signer-fence`;
const get = async () => { const r = await fetch(url, { headers, signal: AbortSignal.timeout(15000) });
  if (!r.ok) throw new Error(`GET HTTP ${r.status}`); return r.json(); };
try {
  const s = await get();
  if (!s.fenced) { console.log("clear"); process.exit(0); }
  const o = s.lastAutoReconcile?.outcome ?? "unknown";
  if (process.argv[1] !== "release" || !["finalized_success", "expired"].includes(o)) { console.log(`kept ${o}`); process.exit(0); }
  const r = await fetch(url, { method: "POST", headers, signal: AbortSignal.timeout(120000),
    body: JSON.stringify({ mode: "reconcile", expectedFenceSha256: s.fenceSha256 }) });
  const after = await get();
  console.log(after.fenced ? `kept ${o} (reconcile HTTP ${r.status})` : `released ${o}`);
} catch (e) { console.log(`error ${String(e.message || e).slice(0, 120)}`); }
'
fence_check() {   # $1 = release | show
  local r; r=$(compose exec -T worker node --input-type=module -e "$FENCE_JS" "${1:-show}" 2>/dev/null | tail -n 1 || true)
  echo "${r:-error worker not reachable}"
}
cmd_fence() {
  compose ps --status running --services 2>/dev/null | grep -qx worker || die "the worker is not running"
  local r; r=$(fence_check show); echo "signer fence: $r"
  case $r in kept\ finalized_success*|kept\ expired*) r=$(fence_check release); echo "reconcile: $r" ;;
             kept*) echo "not released: the worker has not verified the outcome yet (it rechecks every minute); try again later" ;; esac
}

# While running it also checks the miner's own network can reach Flop's mailbox: after Windows sleep or a network
# change, Docker's network can stop connecting out while the PC still can, and the miner then silently misses
# every channel. Two failed checks in a row (the PC itself still reaching the mailbox) restart Docker and the miner.
cmd_keepalive() {
  local log="$T/keepalive.log" last="" st rc mb netfail=0 heals=0 probe wl wsfix=0 ownfail=0 want cur fc
  sudo test -f "$T/miner.env" || die "run setup first"
  mb=$(envget GHOST_MAILBOX_URL)
  klog() { echo "$(date -u +%FT%TZ) $*" | sudo tee -a "$log" >/dev/null; }
  klog "keepalive started (script $VERSION)"
  while true; do
    if sudo test -f "$T/.paused"; then st=paused; netfail=0
    elif running; then
      st=running
      if [ -n "$mb" ] && [[ "$(net_probe "$mb")" == FAILED* ]]; then
        if ! host_reaches "$mb"; then st="running, but this PC cannot reach $mb (internet or Flop down)"; netfail=0
        elif [ $((++netfail)) -lt 2 ]; then st="running, but the miner network cannot reach $mb (rechecking in 10 min)"
        elif [ "$heals" -ge 3 ]; then
          st="the miner network still cannot reach $mb after 3 Docker restarts: run 'wsl --shutdown' in PowerShell, then FLOP Testnet - Start"
        else
          heals=$((heals + 1)); netfail=0; rc=0
          klog "the miner network cannot reach $mb but this PC can: restarting Docker and the miner ($heals/3)"
          { compose down; sudo systemctl restart docker; sleep 5; ( cmd_start ); } > >(sudo tee -a "$log" >/dev/null) 2>&1 || rc=$?
          probe=$(net_probe "$mb"); st="restarted Docker (start exit $rc), outbound: $probe"
          [[ "$probe" == reachable* ]] && heals=0
        fi
      else netfail=0; heals=0
        # Own RPC ($T/rpc.url, re-read every round): after 30 min without an answer the worker moves to the public
        # RPC; it moves back as soon as the own node answers again.
        want=$(rpc_configured); cur=$(envget FLOP_RPC)
        if [ "$want" != "$RPC_PUBLIC" ]; then
          if [ "$(rpc_genesis "$want")" = "$GENESIS" ]; then
            ownfail=0
            if [ "$cur" != "$want" ]; then
              klog "your RPC $want answers again: moving the worker back to it"
              worker_rpc "$want" > >(sudo tee -a "$log" >/dev/null) 2>&1 || true; st="running (back on $want)"
            fi
          elif [ $((++ownfail)) -ge 3 ] && [ "$cur" != "$RPC_PUBLIC" ]; then
            klog "your RPC $want has not answered for 30 min: moving the worker to the public RPC"
            worker_rpc "$RPC_PUBLIC" > >(sudo tee -a "$log" >/dev/null) 2>&1 || true; st="running on the public RPC (yours is down)"
          fi
        elif [[ "$cur" == wss://* ]] && [ "$cur" != "$RPC_PUBLIC" ]; then   # `rpc default` was run meanwhile
          worker_rpc "$RPC_PUBLIC" > >(sudo tee -a "$log" >/dev/null) 2>&1 || true
        fi
        # A fenced signer stops all offers: release it as soon as the worker has verified the outcome.
        fc=$(fence_check release)
        case $fc in
          released*) klog "signer fence $fc: released it (the worker publishes its offer again within 5 min)"; st="running (released a signer fence at $(date +%H:%M))" ;;
          kept*) st="running, signer fenced ($fc): waiting for the worker to verify the outcome" ;;
        esac
        # Worker 0.1.603's force-ack daemon can lose its chain WebSocket (public RPC overload, HTTP 429) and not
        # reconnect, so sessions agents force-open are never acked and expire (8 Dec 2026: 44 expired). When it
        # logs that, restart the worker alone (not the backend): only when no session turn ran in the last 3 min,
        # and at most once an hour.
        # 0.2.15: also "disconnected from wss://…: 1006" (10 Dec 2026), not only "WebSocket is not connected".
        # Never while fenced: Flop's recovery doc says reconcile before a restart.
        if [ $(( $(date +%s) - wsfix )) -ge 3600 ] && [[ "$fc" != kept* ]]; then
          wl=$(compose logs --no-log-prefix --since 10m worker 2>&1 || true)
          if [[ "$wl" == *"force-ack daemon: Error: WebSocket is not connected"* || "$wl" == *"force-ack daemon: Error: disconnected from"* ]] \
             && [[ "$(compose logs --no-log-prefix --since 3m worker 2>&1 || true)" != *"[session] turn"* ]]; then
            wsfix=$(date +%s); rc=0
            klog "the worker's force-ack daemon lost its chain connection: restarting the worker"
            compose restart worker > >(sudo tee -a "$log" >/dev/null) 2>&1 || rc=$?
            st="running (restarted the worker at $(date +%H:%M), exit $rc: its force-ack daemon had lost the chain)"
          fi
        fi
      fi
    elif [ "$(sudo cat "$T/.sponsor-retry-after" 2>/dev/null || echo 0)" -gt "$(date +%s)" ]; then
      st="waiting: the sponsor asked to retry after $(date -d "@$(sudo cat "$T/.sponsor-retry-after")" +%H:%M)"
    else
      st=down; rc=0
      ( cmd_start ) > >(sudo tee -a "$log" >/dev/null) 2>&1 || rc=$?
      case $rc in 0) st=started ;; 3) st="waiting for the sponsor ($(sponsor_state | cut -d' ' -f1))" ;; *) st="start failed (exit $rc)" ;; esac
    fi
    # Log changes, plus a heartbeat every 6 h, so the log stays short.
    if [ "$st" != "$last" ] || { [ "$((10#$(date +%M)))" -lt 10 ] && [ "$((10#$(date +%H) % 6))" = 0 ]; }; then klog "$st"; last=$st; fi
    sleep 600
  done
}

# Encrypted backup of what makes this miner this miner. AES-256 with your passphrase (gpg), written to your
# Linux home; Windows reads it at \\wsl.localhost\flop-miner\home\<you>\. Keep it off this PC, then delete it here.
cmd_backup() {
  local a out
  a=$(address)
  command -v gpg >/dev/null || sudo apt-get install -y -qq gnupg >/dev/null
  out="$HOME/flop-testnet-backup-${a:0:8}-$(date +%Y%m%d).tar.gpg"
  echo "Choose a passphrase you will not lose: without it the backup cannot be opened."
  (umask 077; sudo tar -C "$T" -cf - signer address session-keys/enclave.seed audit-keys/evidence.key \
    | gpg --symmetric --cipher-algo AES256 --pinentry-mode loopback --no-symkey-cache --output "$out" --yes) \
    || { rm -f "$out"; die "backup failed"; }
  echo "Type the passphrase again to check the backup opens:"
  gpg --quiet --pinentry-mode loopback --no-symkey-cache -d "$out" | tar -tf - >/dev/null \
    || { rm -f "$out"; die "the backup did not open with that passphrase (typo?); it was deleted. Run backup again."; }
  echo "written and checked: $out ($(stat -c %s "$out") bytes, encrypted)"
}

cmd_status() {
  local a out; a=$(address)
  step "miner $a"
  out=$(cli miner status "$a" --json || true)
  jq '{registered, stake, calibration: (.calibration // null | if . then {capGflopsPerSec, verifiedJobs, acceptedAt, assuranceTier} else null end)}' <<<"$out" 2>/dev/null \
    || echo "  chain status unavailable"
  echo "explorer: $EXPLORER/account/$a"
  step "sponsor"; echo "  $(sponsor_state | awk '{print "status " $1 ", spendable " $2 " FLOP, automatic miners calibrating " $3}')"
  step "model"; echo "  $(envget MODEL_NAME) ($(envget MODEL_HASH | cut -c1-10)…), GPU_MEMORY_UTILIZATION $(envget GPU_MEMORY_UTILIZATION)"
  step "gateway catalog"
  curl -fsS -m 20 "$GATEWAY/v1/models" | jq -r --arg s "$(envget OPENROUTER_MODEL_SLUG)" \
    '[.data[].id] | "  serves: \(join(", "))" + (if index($s) then "" else "  ($s not listed yet)" end)' 2>/dev/null || echo "  gateway unreachable"
  step "offer (what agents see)"
  local ol; ol=$(offer_line || true); echo "  ${ol:-not listed in the mailbox right now}"
  echo "  on-demand POST /session/offer -> $(curl -s -o /dev/null -m 15 -w '%{http_code}' -X POST "https://$(envget SESSION_PUBLIC_HOST)/session/offer" || echo '?')"
  step "tunnel"; echo "  $TUNNEL_UNIT: $(systemctl is-active "$TUNNEL_UNIT" 2>/dev/null || true), https://$(envget SESSION_PUBLIC_HOST)/session/info -> $(public_code)"
  step "containers"; compose ps --format 'table {{.Service}}\t{{.Status}}' 2>/dev/null || true
  step "outbound from the miner network"
  local mb; mb=$(envget GHOST_MAILBOX_URL)
  echo "  packet size $(sudo docker network inspect flop-testnet_default -f '{{index .Options "com.docker.network.driver.mtu"}}' 2>/dev/null || echo '?') (wanted $MINER_MTU)"
  [ -n "$mb" ] && echo "  $mb -> $(net_probe "$mb")"
  step "autostart"
  if sudo test -f "$T/.paused"; then echo "  paused (FLOP Testnet - Start resumes it)"
  else echo "  $(sudo tail -n 1 "$T/keepalive.log" 2>/dev/null || echo 'no keepalive log yet (task not installed or not started)')"; fi
  step "versions"
  echo "  worker $(img_label "$(envget FLOP_WORKER_IMAGE)"), backend $(img_label "$(envget FLOP_BACKEND_IMAGE)"), cli $(img_label "$(envget FLOP_CLI)"), pack $PACK_NAME, script $VERSION"
  echo "  RPC: worker on $(envget FLOP_RPC)$( [ "$(rpc_configured)" != "$RPC_PUBLIC" ] && echo ", yours: $(rpc_configured)")"
  if compose ps --status running --services 2>/dev/null | grep -qx worker; then
    step "signer fence"; echo "  $(fence_check show)  (if kept finalized_success: ./flop-testnet-miner.sh fence)"
    step "Flop's self-check (first FAIL is why the gateway does not list the miner)"
    pack ./self-check.sh --no-tls 2>&1 | sed 's/^/  /' || true
  fi
}

cmd_update() {
  sudo test -f "$T/miner.env" || die "run setup first"
  local was=0 name old new backend_changed=0 old_cli old_worker old_backend
  compose ps --status running --services 2>/dev/null | grep -qx worker && was=1
  old_cli=$(envget FLOP_CLI); old_worker=$(envget FLOP_WORKER_IMAGE); old_backend=$(envget FLOP_BACKEND_IMAGE)
  # A worker release can need the newer pack (28 Nov: the GPU inventory gained pci.device_id, which worker
  # 0.1.603 requires before it accepts its calibration).
  fetch_pack
  step "official :stable images"
  for name in cli:FLOP_CLI miner-worker:FLOP_WORKER_IMAGE miner-vllm-toploc:FLOP_BACKEND_IMAGE; do
    old=$(envget "${name#*:}"); new=$(pin_stable "${name%%:*}")
    if [ "$old" = "$new" ]; then echo "  ${name%%:*} $(img_label "$new") (unchanged)"
    else echo "  ${name%%:*} $(img_label "$old") -> $(img_label "$new")"; envset "${name#*:}" "$new"
         [ "${name%%:*}" = miner-vllm-toploc ] && backend_changed=1; fi
  done
  ver_ge "$(img_label "$(envget FLOP_WORKER_IMAGE)")" "$WORKER_FLOOR" || die "worker below $WORKER_FLOOR"
  step "decode policy"
  # Same model: decode-policy.sh keeps the current policy if the chain still allowlists it.
  pack timeout 180 ./decode-policy.sh "$T/miner.env" | sed 's/^/  /' || die "$POLICY_FAIL"
  if [ "$backend_changed" = 1 ]; then
    # Only a new backend can change whether the model fits the GPU. Keep the old pass aside for a rollback.
    sudo install -d -m 700 "$T/.prev-gpu-ok"
    sudo find "$T" -maxdepth 1 -name '.gpu-ok-*' -exec mv -t "$T/.prev-gpu-ok" {} +
    step "GPU load test on the new backend"
    # The running backend holds its share of the GPU: stop worker AND backend, or the test can never fit.
    compose stop worker backend >/dev/null 2>&1 || true
    if ! gpu_test; then
      envset FLOP_CLI "$old_cli"; envset FLOP_WORKER_IMAGE "$old_worker"; envset FLOP_BACKEND_IMAGE "$old_backend"
      sudo find "$T/.prev-gpu-ok" -maxdepth 1 -name '.gpu-ok-*' -exec mv -t "$T" {} +
      sudo rmdir "$T/.prev-gpu-ok" 2>/dev/null || true
      echo "  rolled back to backend $(img_label "$old_backend") and worker $(img_label "$old_worker")"
      if [ "$was" = 1 ]; then step "restarting the miner on the previous images"; cmd_start; fi
      die "the new backend did not fit on the GPU (see above), so the previous images stay in use. Free GPU memory and run ./flop-testnet-miner.sh update again"
    fi
    sudo rm -rf "$T/.prev-gpu-ok"
  fi
  if [ "$was" = 1 ]; then cmd_start
  else echo "updated; start with ./flop-testnet-miner.sh start (or let the autostart task do it)"; fi
}

# The minimum escrow agents must offer: MIN_ESCROW, else the saved value, else 0.5 FLOP. On 2 Dec 2026 the 100
# Qwen3-1.7B offers in the mailbox asked: 37 the pack floor (~0.00000002), median 0.5, top quarter 4.5 to 30.
# Agents get 1 FLOP a day from the faucet, so above ~0.9 a miner shuts out every faucet-funded agent.
min_escrow() {
  local m=${MIN_ESCROW:-$(envget SESSION_OFFER_MIN_ESCROW_FLOP)}; m=${m:-0.5}
  [[ "$m" =~ ^[0-9]+(\.[0-9]{1,18})?$ ]] || die "MIN_ESCROW must be a decimal FLOP amount such as 0.5"
  awk -v m="$m" 'BEGIN { exit !(m + 0 >= 0.01 && m + 0 <= 100) }' || die "MIN_ESCROW must be between 0.01 and 100 FLOP"
  echo "$m"
}
offer_line() {   # this miner's newest standing offer as the mailbox lists it to agents
  curl -fsS -m 20 "$(envget SESSION_OFFER_INDEXER_URL)/api/session-offers?miner=$(address)&model=$(envget MODEL_HASH)&limit=5" 2>/dev/null \
    | jq -r '[.data[].offer] | sort_by(.expiry | tonumber) | last // empty
             | "min escrow \((.minEscrow | tonumber) / 1e18) FLOP, up to \(.maxTurns) turns in \(.maxDuration) s, valid to block \(.expiry)"' 2>/dev/null
}
# Point the worker at an RPC: your own node (wss://…) or `default` (Flop's public one). Restarts the worker only.
worker_rpc() {
  envset FLOP_RPC "$1"
  if running; then compose up -d --no-deps --force-recreate worker; fi
}
cmd_rpc() {
  local u=${1:-}
  sudo test -f "$T/miner.env" || die "run setup first"
  case "$u" in
    "")
      echo "configured: $(rpc_configured)$( [ "$(rpc_configured)" = "$RPC_PUBLIC" ] && echo ' (public)')"
      echo "worker uses: $(envget FLOP_RPC)"; return ;;
    default|public)
      sudo rm -f "$T/rpc.url"; RPC=$RPC_PUBLIC ;;
    wss://*)
      [ "$(rpc_genesis "$u")" = "$GENESIS" ] || die "$u does not answer with FLOP Testnet's genesis (asked ${u/wss:/https:}); nothing changed"
      echo "$u" | sudo tee "$T/rpc.url" >/dev/null; sudo chmod 644 "$T/rpc.url"; RPC=$u ;;
    *) die "usage: $0 rpc [wss://your-node | default]" ;;
  esac
  worker_rpc "$RPC"
  echo "  the worker now uses $RPC"
}
cmd_offer() {
  sudo test -f "$T/miner.env" || die "run setup first"
  local m; m=$(min_escrow)
  envset SESSION_OFFER_MIN_ESCROW_FLOP "$m"
  envset SESSION_OFFER_ON_DEMAND 1
  echo "offer: agents pay at least $m FLOP per session; on-demand offers (POST /session/offer) on"
  if compose ps --status running --services 2>/dev/null | grep -qx worker; then
    step "worker (restart to apply)"; compose up -d worker
    echo "  the new offer is published within about 5 minutes; check it with ./flop-testnet-miner.sh status (== offer)"
  fi
}

cmd_retire() {
  local a; a=$(address)
  echo "This deregisters miner $a on Testnet. The sponsored stake unbonds back to the sponsor,"
  echo "and this account cannot be sponsored again. Type the miner address to confirm:"
  local typed; read -r typed
  [ "$typed" = "$a" ] || die "address did not match; nothing done"
  compose stop worker 2>/dev/null || true
  pack ./retire.sh
}

[[ "${BASH_SOURCE[0]}" == "$0" ]] || return 0   # sourced (tests): define functions only
case "${1:-}" in
  version) echo "flop-testnet-miner.sh $VERSION ($PACK_NAME)"; exit ;;
  setup|tunnel|start|up|status|logs|down|update|retire|keepalive|backup|offer|rpc|fence) ;;
  *) sed -n '2,42p' "$0"; exit 1 ;;
esac
# At Windows logon the autostart task can arrive before Docker is up inside the distro: give it 2 minutes.
if [ "$1" = keepalive ]; then for _ in $(seq 1 24); do sudo docker info >/dev/null 2>&1 && break; sleep 5; done; fi
need_docker
RPC=$(rpc_configured)
case "$1" in
  setup)    cmd_setup ;;
  tunnel)   cmd_tunnel ;;
  start|up) cmd_start ;;
  status)   cmd_status ;;
  logs)     compose logs -f --tail 50 worker ;;
  down)     cmd_down ;;
  update)   cmd_update ;;
  retire)   cmd_retire ;;
  keepalive) cmd_keepalive ;;
  backup)   cmd_backup ;;
  offer)    cmd_offer ;;
  rpc)      cmd_rpc "${2:-}" ;;
  fence)    cmd_fence ;;
esac
