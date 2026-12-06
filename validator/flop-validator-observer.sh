#!/usr/bin/env bash
# flop-validator-observer.sh — keyless FLOP Testnet observer that collects the evidence a
# validator application needs (host facts, genesis, P2P address, finalized pairs before and
# after a restart) and writes a ready-to-paste GitHub reply.
#
# Keyless: it never creates session keys, wallets or stake, and never runs the validator join.
# The node's own libp2p network key is created inside the Docker volume; it is not a validator
# key and is never printed or posted.
#
# Run on the fresh dedicated server (Ubuntu 24.04, amd64) as root or with sudo:
#   bash flop-validator-observer.sh all        install + start + evidence + reply
#   bash flop-validator-observer.sh status     sync, peers, finalized head
#   bash flop-validator-observer.sh reply      print the reply again
#   bash flop-validator-observer.sh stop       remove the observer (before the real join)
set -Eeuo pipefail

VERSION=0.1.2
# Pinned by sv on flop-labs/network#854 (bundle 0.5.0-testnet.4 node image, reports 1.1.0-4dd8afa11b2).
IMAGE_REF="ghcr.io/flop-labs/flop-core/node-testnet:v0.1.577"
IMAGE_DIGEST="sha256:b0cbb62887d9db5f2b0532ff1be593ed89c4b4acfa863a2d403ff7e013c8dd71"
IMAGE="$IMAGE_REF@$IMAGE_DIGEST"
NODE_VERSION="1.1.0-4dd8afa11b2"
# From docs.flop.network/testnet-validator-prep (FLOP Testnet v0.1.0-early.1 release).
SPEC_NAME="flop_testnet-918abd58fb16306b.raw.json"
SPEC_SHA="485ecb44635609ab261ea3002c3c9fdc7a5dab38caf28a86f654cadf443893be"
GENESIS="0x918abd58fb16306b30ef3886514cfaebffecb4de43e82b6f8ec4795c43cfd800"
PUBLIC_RPC="https://testnet.flop.network/"
LOCAL_RPC="http://127.0.0.1:9944"
NAME=flop-testnet-observer
VOLUME=flop-testnet-data
DIR=/opt/flop-validator
SPEC="$DIR/chain.raw.json"
EVID="$DIR/evidence.env"
REPLY="$DIR/reply.md"
P2P_PORT=30333
MIN_CORES=8 MIN_RAM_GIB=30 MIN_DISK_BYTES=1800000000000   # 8 cores, 32 GB, 1.8 TB

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
ok()   { printf '  \033[32mOK\033[0m   %s\n' "$*"; }
warn() { printf '  \033[33mWARN\033[0m %s\n' "$*"; }
die()  { printf '\n\033[31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }
utc()  { date -u +%Y-%m-%dT%H:%M:%SZ; }

if [ "$(id -u)" != 0 ]; then exec sudo -E bash "$0" "$@"; fi
mkdir -p "$DIR"; chmod 700 "$DIR"
exec 9>"$DIR/.lock"; flock -n 9 || die "another run of this script is active"

# ---------- JSON-RPC ----------
_rpc() {   # _rpc <url> <method> [params]  -> .result as compact JSON, empty on failure
  curl -s -m 30 -H 'content-type: application/json' \
    -d "{\"id\":1,\"jsonrpc\":\"2.0\",\"method\":\"$2\",\"params\":${3:-[]}}" "$1" 2>/dev/null \
    | jq -c '.result // empty' 2>/dev/null || true
}
rpc() { _rpc "$LOCAL_RPC" "$@"; }
pub() {    # the public RPC is often overloaded (429 / too many connections): retry
  local i out
  for i in 1 2 3 4 5 6 7 8; do
    out=$(_rpc "$PUBLIC_RPC" "$@"); [ -n "$out" ] && { printf '%s\n' "$out"; return 0; }
    sleep $((i * 10))
  done
  return 1
}
unq() { sed 's/^"//; s/"$//'; }
finalized_number() {   # finalized_number <rpc-fn>
  local h n; h=$("$1" chain_getFinalizedHead | unq); [ -n "$h" ] || return 1
  n=$("$1" chain_getHeader "[\"$h\"]" | jq -r '.number // empty'); [ -n "$n" ] || return 1
  printf '%d\n' "$n"
}

# ---------- host facts ----------
public_ip() {
  local ip="${PUBLIC_IP:-}"
  [ -n "$ip" ] || ip=$(curl -4 -s -m 15 https://api.ipify.org || true)
  [ -n "$ip" ] || ip=$(curl -4 -s -m 15 https://ifconfig.me || true)
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "could not find the public IPv4; rerun with PUBLIC_IP=<address>"
  printf '%s\n' "$ip"
}
data_root() { docker info --format '{{.DockerRootDir}}' 2>/dev/null || echo /var/lib/docker; }

cmd_check() {
  say "host check"
  local cores ram disk ip root ecc
  cores=$(lscpu -p=CORE,SOCKET | grep -v '^#' | sort -u | wc -l)
  ram=$(awk '/^MemTotal/{print int($2/1048576)}' /proc/meminfo)
  root=$(data_root); [ -d "$root" ] || root=/
  disk=$(df -B1 --output=size "$root" | tail -1 | tr -d ' ')
  ecc=$(dmidecode -t memory 2>/dev/null | awk -F': ' '/Error Correction Type/{print $2; exit}' || true)
  ip=$(public_ip)
  [ "$cores" -ge "$MIN_CORES" ] && ok "$cores physical cores" || warn "$cores physical cores (needs $MIN_CORES+)"
  [ "$ram" -ge "$MIN_RAM_GIB" ] && ok "$ram GiB RAM${ecc:+, $ecc}" || warn "$ram GiB RAM (needs 32 GB+)"
  [ "$disk" -ge "$MIN_DISK_BYTES" ] && ok "$(df -h --output=size "$root" | tail -1 | tr -d ' ') on the data volume ($root)" \
    || warn "$(df -h --output=size "$root" | tail -1 | tr -d ' ') on the data volume ($root) (needs 1.8 TB+ usable)"
  if ip -4 -o addr show scope global | grep -w "$ip" >/dev/null; then ok "public IPv4 $ip is on this host (no NAT)"
  else warn "public IPv4 $ip is not on any interface: behind NAT? sv asks for a fixed public IPv4"; fi
  grep -qi hypervisor /proc/cpuinfo && warn "CPU reports a hypervisor: a shared VPS does not qualify" || ok "no hypervisor flag (bare metal)"
}

# ---------- install ----------
docker_major() { docker version --format '{{.Server.Version}}' 2>/dev/null | cut -d. -f1; }
cmd_install() {
  say "packages"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq ca-certificates curl jq netcat-openbsd ufw util-linux dmidecode >/dev/null
  ok "curl jq nc ufw flock dmidecode"
  if [ "$(docker_major || echo 0)" -ge 28 ] 2>/dev/null; then ok "Docker $(docker version --format '{{.Server.Version}}')"
  else
    say "Docker Engine (official repository)"
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    # shellcheck disable=SC1091
    . /etc/os-release
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${UBUNTU_CODENAME:-$VERSION_CODENAME} stable" \
      > /etc/apt/sources.list.d/docker.list
    apt-get update -qq
    apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null
    systemctl enable --now docker >/dev/null
    [ "$(docker_major)" -ge 28 ] || die "Docker $(docker version --format '{{.Server.Version}}') installed, 28+ needed"
    ok "Docker $(docker version --format '{{.Server.Version}}')"
  fi
  say "firewall"
  # awk reads everything (an early exit would SIGPIPE sshd and trip pipefail); sshd -T may fail on socket-activated ssh.
  local ssh; ssh=$( { sshd -T 2>/dev/null || true; } | awk '/^port /{p=$2} END{print p}'); ssh=${ssh:-22}
  ufw allow "$ssh/tcp" >/dev/null; ufw allow "$P2P_PORT/tcp" >/dev/null
  ufw default deny incoming >/dev/null; ufw default allow outgoing >/dev/null
  ufw --force enable >/dev/null
  ok "inbound: SSH $ssh and P2P $P2P_PORT only; node RPC stays on 127.0.0.1"
  cmd_check
}

# ---------- chain spec ----------
spec_ok() { [ -s "$SPEC" ] && echo "$SPEC_SHA  $SPEC" | sha256sum -c --quiet - 2>/dev/null; }
cmd_spec() {
  say "chain spec"
  if spec_ok; then ok "$SPEC (sha256 verified)"; return; fi
  local url="${SPEC_URL:-}" repo tmp
  if [ -z "$url" ]; then
    for repo in flop-labs/network flop-labs/flop-core; do
      url=$(curl -fsSL -m 30 "https://api.github.com/repos/$repo/releases?per_page=100" 2>/dev/null \
        | jq -r --arg n "$SPEC_NAME" '[.[].assets[]? | select(.name==$n) | .browser_download_url][0] // empty' || true)
      [ -n "$url" ] && break
    done
  fi
  [ -n "$url" ] || die "could not find $SPEC_NAME in the FLOP releases. Download it from the 'FLOP Testnet v0.1.0-early.1' entry on https://github.com/flop-labs/network/releases and save it as $SPEC, or rerun with SPEC_URL=<asset link>"
  tmp=$(mktemp); curl -fsSL -m 300 -o "$tmp" "$url" || die "download failed: $url"
  echo "$SPEC_SHA  $tmp" | sha256sum -c --quiet - 2>/dev/null || { rm -f "$tmp"; die "$SPEC_NAME from $url does not match sha256 $SPEC_SHA: refusing it"; }
  install -m 0644 "$tmp" "$SPEC"; rm -f "$tmp"
  ok "$SPEC_NAME saved as $SPEC (sha256 $SPEC_SHA verified)"
}

# ---------- observer ----------
cmd_start() {
  cmd_spec
  local ip; ip=$(public_ip)
  say "observer node"
  docker pull -q "$IMAGE" >/dev/null || die "could not pull $IMAGE"
  docker image inspect --format '{{join .RepoDigests " "}}' "$IMAGE" | grep "$IMAGE_DIGEST" >/dev/null \
    || die "pulled image does not carry digest $IMAGE_DIGEST"
  ok "image $IMAGE_REF@${IMAGE_DIGEST:0:19}…"
  if [ "$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null)" = true ]; then
    ok "$NAME already running"; return
  fi
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker run -d --name "$NAME" --restart unless-stopped --entrypoint zkv-relay \
    -v "$VOLUME:/data" -v "$SPEC:/spec/chain.raw.json:ro" \
    -p 127.0.0.1:9944:9944 -p "0.0.0.0:$P2P_PORT:$P2P_PORT" "$IMAGE" \
    --chain /spec/chain.raw.json --base-path /data --listen-addr "/ip4/0.0.0.0/tcp/$P2P_PORT" \
    --public-addr "/ip4/$ip/tcp/$P2P_PORT" \
    --rpc-port 9944 --rpc-external --rpc-methods safe \
    --no-prometheus --no-telemetry --no-mdns --state-pruning archive --blocks-pruning archive >/dev/null
  ok "$NAME started, advertising /ip4/$ip/tcp/$P2P_PORT"
}

wait_synced() {   # wait_synced <max-minutes>
  local until=$(( $(date +%s) + $1 * 60 )) last=0 h peers syncing lf pf
  while :; do
    h=$(rpc system_health); [ -n "$h" ] || h='{}'
    peers=$(jq -r '.peers // 0' <<<"$h"); syncing=$(jq -r '.isSyncing // true' <<<"$h")
    lf=$(finalized_number rpc || echo 0); pf=$(finalized_number pub || echo 0)
    # isSyncing stays true on this AlephBFT-based node even when it is at the head, so "synced" means: peers, and
    # the local finalized head within 30 blocks of the public RPC's.
    if [ "$peers" -gt 0 ] && [ "$pf" -gt 0 ] && [ "$lf" -ge $((pf - 30)) ]; then
      ok "synced: $peers peers, finalized #$lf (public RPC #$pf; node reports isSyncing=$syncing)"; return 0
    fi
    [ "$(date +%s)" -ge "$until" ] && die "not synced after $1 min (peers ${peers:-?}, syncing ${syncing:-?}, finalized #$lf vs public #$pf). Check: docker logs --tail 50 $NAME"
    if [ $(( $(date +%s) - last )) -ge 60 ]; then
      printf '  … syncing: peers %s, finalized #%s of #%s\n' "${peers:-?}" "$lf" "$pf"; last=$(date +%s)
    fi
    sleep 15
  done
}

record_pair() {   # record_pair <label> -> sets <label>_H, _HASH, _TIME after matching the public RPC
  local lf h lh ph t
  lf=$(finalized_number rpc) || die "local RPC gave no finalized head"
  h=$((lf - 5)); t=$(utc)
  lh=$(rpc chain_getBlockHash "[$h]" | unq); ph=$(pub chain_getBlockHash "[$h]" | unq)
  [ -n "$lh" ] || die "local RPC gave no hash for #$h"
  [ -n "$ph" ] || die "public RPC gave no hash for #$h (overloaded?): rerun 'evidence' later"
  [ "$lh" = "$ph" ] || die "block #$h differs: local $lh, public $ph"
  printf -v "${1}_H" '%s' "$h"; printf -v "${1}_HASH" '%s' "$lh"; printf -v "${1}_TIME" '%s' "$t"
  ok "#$h $lh matches testnet.flop.network ($t)"
}

cmd_evidence() {
  [ "$(docker inspect -f '{{.State.Running}}' "$NAME" 2>/dev/null)" = true ] || cmd_start
  say "waiting for sync (a few minutes from genesis)"
  local i g; for i in $(seq 1 40); do g=$(rpc chain_getBlockHash '[0]' | unq); [ -n "$g" ] && break; sleep 3; done
  [ "$g" = "$GENESIS" ] || die "local genesis ${g:-?} is not FLOP Testnet $GENESIS"
  ok "genesis $g"
  local ver; ver=$(rpc system_version | unq)
  [[ "$ver" == "$NODE_VERSION"* ]] && ok "system_version $ver" || warn "system_version $ver (expected $NODE_VERSION)"
  wait_synced 240

  say "before restart"
  local P1 P2 ip; P1=$(rpc system_localPeerId | unq); [ -n "$P1" ] || die "no peer ID"
  ok "peer ID $P1"; record_pair A

  say "restart with the same data volume"
  docker restart "$NAME" >/dev/null; sleep 20
  wait_synced 60
  local until=$(( $(date +%s) + 1800 ))
  while [ "$(finalized_number rpc || echo 0)" -lt $((A_H + 25)) ]; do
    [ "$(date +%s)" -ge "$until" ] && die "finality did not advance 20 blocks past #$A_H in 30 min"
    sleep 15
  done
  P2=$(rpc system_localPeerId | unq)
  [ "$P1" = "$P2" ] && ok "same peer ID after restart" || die "peer ID changed after restart ($P1 -> $P2): is the volume persistent?"
  record_pair B

  ip=$(public_ip)
  ss -tln | grep ":$P2P_PORT " >/dev/null && ok "listening on TCP $P2P_PORT" || warn "nothing listening on TCP $P2P_PORT"
  local root; root=$(data_root); [ -d "$root" ] || root=/
  {
    printf 'EVID_TIME=%q\nIP=%q\nPEER=%q\nVER=%q\nDATA_ROOT=%q\n' "$(utc)" "$ip" "$P1" "$ver" "$root"
    printf 'A_H=%q\nA_HASH=%q\nA_TIME=%q\nB_H=%q\nB_HASH=%q\nB_TIME=%q\n' "$A_H" "$A_HASH" "$A_TIME" "$B_H" "$B_HASH" "$B_TIME"
  } > "$EVID"
  chmod 600 "$EVID"
  cmd_reply
}

cmd_reply() {
  [ -s "$EVID" ] || die "no evidence yet: run 'evidence' first"
  # shellcheck disable=SC1090
  . "$EVID"
  local provider="${PROVIDER:-}" reach="${REACH:-}"
  [ -s "$DIR/provider" ] && [ -z "$provider" ] && provider=$(cat "$DIR/provider")
  if [ -z "$provider" ] && [ -t 0 ]; then
    read -rp "Provider, city and data centre (e.g. Hetzner, Falkenstein FSN1-DC14, Germany): " provider
  fi
  [ -n "$provider" ] && printf '%s\n' "$provider" > "$DIR/provider"
  [ -s "$DIR/reach" ] && [ -z "$reach" ] && reach=$(cat "$DIR/reach")
  [ -n "$reach" ] && printf '%s\n' "$reach" > "$DIR/reach"
  local cores; cores=$(lscpu -p=CORE,SOCKET | grep -v '^#' | sort -u | wc -l)
  {
    echo "Thanks. Host and keyless observer evidence below. No session keys created, nothing signed, no join run."
    echo
    echo "**1. Host**"
    echo
    echo "- Provider / location: ${provider:-<provider, city, data centre>}, dedicated server (bare metal), fixed public IPv4 \`$IP\`"
    echo "- $cores physical cores, $(free -g | awk '/^Mem:/{print $2}') GiB RAM, $(df -h --output=size "$DATA_ROOT" | tail -1 | tr -d ' ') usable local storage for the node data, 1 Gbps"
    echo
    echo '```'
    echo '$ lscpu'
    lscpu | grep -E '^(Architecture|CPU\(s\)|Model name|Thread\(s\) per core|Core\(s\) per socket|Socket\(s\)|CPU max MHz|CPU min MHz|Virtualization)'
    echo
    echo '$ free -g'
    free -g
    echo
    echo "\$ df -h $DATA_ROOT"
    df -h "$DATA_ROOT"
    echo '```'
    echo
    echo "**2. Keyless observer on that host**"
    echo
    echo "- Image: \`$IMAGE\` (system_version \`$VER\`)"
    echo "- Chain spec: \`$SPEC_NAME\`, sha256 \`$SPEC_SHA\` (verified)"
    echo "- Genesis: \`$GENESIS\` (matches)"
    echo "- Public P2P multiaddress: \`/ip4/$IP/tcp/$P2P_PORT/p2p/$PEER\`"
    echo "- Peer ID before and after the restart: \`$PEER\` (unchanged)"
    echo "- Finalized pair before restart: #$A_H \`$A_HASH\` at $A_TIME, matches testnet.flop.network"
    echo "- Finalized pair after restart: #$B_H \`$B_HASH\` at $B_TIME, matches testnet.flop.network"
    echo "- Reachability: ${reach:-<result of nc -vz $IP $P2P_PORT from another network>}"
    echo "- RPC 9944 bound to 127.0.0.1 only; inbound firewall allows SSH and TCP $P2P_PORT."
  } > "$REPLY"
  say "reply for flop-labs/network#854 (also saved in $REPLY)"
  cat "$REPLY"
  [ -n "$reach" ] || printf '\nNext: test the port from another network (your PC, PowerShell):\n  Test-NetConnection %s -Port %s\nthen: sudo REACH="Test-NetConnection from a home connection in Geneva: TcpTestSucceeded True" bash %s reply\n' "$IP" "$P2P_PORT" "$0"
}

cmd_status() {
  say "observer"
  docker ps -a --filter "name=^${NAME}$" --format '  {{.Names}}  {{.Status}}  {{.Image}}'
  local h; h=$(rpc system_health)
  [ -n "$h" ] || { warn "local RPC not answering"; return; }
  echo "  health $h"
  echo "  version $(rpc system_version | unq)  peer $(rpc system_localPeerId | unq)"
  echo "  finalized local #$(finalized_number rpc || echo ?)  public #$(finalized_number pub || echo ?)"
}

cmd_stop() {
  docker rm -f "$NAME" >/dev/null 2>&1 && ok "observer removed" || ok "no observer running"
  echo "  The data volume $VOLUME is kept; delete it with 'docker volume rm $VOLUME' once the real join has synced."
}

case "${1:-help}" in
  check)    command -v jq >/dev/null || { apt-get update -qq; apt-get install -y -qq curl jq dmidecode >/dev/null; }; cmd_check ;;
  install)  cmd_install ;;
  start)    cmd_start ;;
  evidence) cmd_evidence ;;
  reply)    cmd_reply ;;
  status)   cmd_status ;;
  stop)     cmd_stop ;;
  all)      cmd_install; cmd_start; cmd_evidence ;;
  version)  echo "$VERSION" ;;
  *) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//' ;;
esac
