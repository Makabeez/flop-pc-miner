#!/usr/bin/env bash
# flop-rpc-node.sh: your own FLOP Testnet RPC node, so your miner and agent stop depending on the public RPC
# (which drops WebSockets, rate-limits with HTTP 429 and sometimes answers from a node that lacks the block).
#
# Runs one keyless node (no session keys, no account, not a validator) in Docker on a Linux server, with its
# RPC bound to 127.0.0.1 only, and publishes that RPC over HTTPS/WSS through a Cloudflare tunnel on a hostname
# of your own domain. No inbound RPC port is opened. The node's P2P port (30334) is public, like any node's.
#
# On a validator host it runs beside the validator without touching it (own container, volume and ports).
#
#   bash flop-rpc-node.sh install           start the node and wait until it has synced
#   bash flop-rpc-node.sh tunnel <hostname> publish it as https://<hostname> / wss://<hostname> (Cloudflare)
#   bash flop-rpc-node.sh status            sync state and a test call through the hostname
#   bash flop-rpc-node.sh stop              remove the container (the synced data volume is kept)
#
# Then point the miner at it:  ./flop-testnet-miner.sh rpc wss://<hostname>
# and the agent spender:       FLOP_RPC_URL=https://<hostname>/ (see testnet/README.md)
set -euo pipefail

VERSION=0.1.0
NAME=flop-rpc
VOLUME=flop-rpc-data
DIR=/opt/flop-rpc
IMAGE=ghcr.io/flop-labs/flop-core/node-testnet:v0.1.577@sha256:b0cbb62887d9db5f2b0532ff1be593ed89c4b4acfa863a2d403ff7e013c8dd71
SPEC_SHA=485ecb44635609ab261ea3002c3c9fdc7a5dab38caf28a86f654cadf443893be
GENESIS=0x918abd58fb16306b30ef3886514cfaebffecb4de43e82b6f8ec4795c43cfd800
PUBLIC_RPC=https://testnet.flop.network/
RPC_PORT=${RPC_PORT:-9945}      # host loopback port (the validator join keeps its own RPC on another one)
P2P_PORT=${P2P_PORT:-30334}     # 30333 stays the validator's
TUNNEL=flop-rpc

say() { printf '\n== %s\n' "$*"; }
die() { echo "error: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run as root"

rpc() { # rpc <url> <method> [params]
  curl -fsS -m 20 -H 'content-type: application/json' \
    -d "{\"id\":1,\"jsonrpc\":\"2.0\",\"method\":\"$2\",\"params\":${3:-[]}}" "$1" 2>/dev/null | jq -c '.result // empty' 2>/dev/null || true
}
local_rpc() { rpc "http://127.0.0.1:$RPC_PORT" "$@"; }
finalized_number() { # <url>
  local h; h=$(rpc "$1" chain_getFinalizedHead | tr -d '"'); [ -n "$h" ] || return 0
  rpc "$1" chain_getHeader "[\"$h\"]" | jq -r '.number // empty' | xargs -r printf '%d\n'
}

public_ip() {
  ip -4 -o addr show scope global | awk '{print $4}' | cut -d/ -f1 \
    | grep -vE '^(10|127|169\.254|192\.168)\.|^172\.(1[6-9]|2[0-9]|3[01])\.' | head -n1
}

spec() {
  # Reuse a chain spec already on this host (validator bundle or observer kit), else download the release asset.
  mkdir -p "$DIR"
  local c
  for c in "$DIR/chain.raw.json" /opt/flop-join/validator-public-testnet/chain.raw.json /opt/flop-validator/chain.raw.json; do
    if [ -f "$c" ] && echo "$SPEC_SHA  $c" | sha256sum -c --status -; then
      [ "$c" = "$DIR/chain.raw.json" ] || cp "$c" "$DIR/chain.raw.json"
      echo "  chain spec $DIR/chain.raw.json (sha256 ${SPEC_SHA:0:8}… verified)"; return
    fi
  done
  local url; url=$(curl -fsSL https://api.github.com/repos/flop-labs/network/releases \
    | jq -r '[.[].assets[] | select(.name=="flop_testnet-918abd58fb16306b.raw.json") | .browser_download_url][0] // empty')
  [ -n "$url" ] || die "chain spec not found; put flop_testnet-918abd58fb16306b.raw.json at $DIR/chain.raw.json"
  curl -fsSLo "$DIR/chain.raw.json" "$url"
  echo "$SPEC_SHA  $DIR/chain.raw.json" | sha256sum -c - >/dev/null || { rm -f "$DIR/chain.raw.json"; die "chain spec checksum mismatch"; }
  echo "  chain spec downloaded and verified"
}

cmd_install() {
  command -v docker >/dev/null || die "Docker is not installed"
  command -v jq >/dev/null || { apt-get update -qq && apt-get install -y -qq jq >/dev/null; }
  local ip; ip=$(public_ip); [ -n "$ip" ] || die "no public IPv4 on this host"
  say "chain spec"; spec
  say "node $NAME (keyless, RPC on 127.0.0.1:$RPC_PORT, P2P $P2P_PORT)"
  if [[ $'\n'"$(docker ps -a --format '{{.Names}}')"$'\n' == *$'\n'"$NAME"$'\n'* ]]; then
    echo "  $NAME already exists ($(docker inspect -f '{{.State.Status}}' "$NAME")); starting it"
    docker start "$NAME" >/dev/null
  else
    docker pull -q "$IMAGE" >/dev/null
    docker run -d --name "$NAME" --restart unless-stopped --entrypoint zkv-relay \
      -v "$VOLUME:/data" -v "$DIR/chain.raw.json:/spec/chain.raw.json:ro" \
      -p "127.0.0.1:$RPC_PORT:9944" -p "0.0.0.0:$P2P_PORT:$P2P_PORT" "$IMAGE" \
      --chain /spec/chain.raw.json --base-path /data --name "rpc-$(hostname -s)" \
      --listen-addr "/ip4/0.0.0.0/tcp/$P2P_PORT" --public-addr "/ip4/$ip/tcp/$P2P_PORT" \
      --rpc-port 9944 --rpc-external --rpc-methods safe --rpc-cors all --rpc-max-connections 200 \
      --state-pruning archive --blocks-pruning archive \
      --no-prometheus --no-telemetry --no-mdns >/dev/null
    echo "  started"
  fi
  say "sync (a full sync from genesis takes a while; Ctrl+C is safe, the node keeps syncing)"
  local g="" i=0 pf lf peers
  while [ -z "$g" ] && [ $i -lt 30 ]; do g=$(local_rpc chain_getBlockHash '[0]' | tr -d '"'); [ -n "$g" ] || sleep 5; i=$((i+1)); done
  [ "$g" = "$GENESIS" ] || die "node answers genesis '${g:-none}', expected $GENESIS"
  echo "  genesis $GENESIS (matches)"
  while true; do
    pf=$(finalized_number "$PUBLIC_RPC"); lf=$(finalized_number "http://127.0.0.1:$RPC_PORT")
    peers=$(local_rpc system_health | jq -r '.peers // 0')
    printf '  %s  peers %s, finalized local %s / public %s\n' "$(date +%H:%M:%S)" "$peers" "${lf:-?}" "${pf:-?}"
    if [ -n "$pf" ] && [ -n "$lf" ] && [ "$peers" -gt 0 ] && [ "$lf" -ge $((pf - 30)) ]; then break; fi
    sleep 60
  done
  echo "  synced. Next: bash $0 tunnel <hostname>"
}

cmd_tunnel() {
  local host=${1:-}
  [[ "$host" =~ ^[a-z0-9-]+(\.[a-z0-9-]+)+$ ]] || die "usage: $0 tunnel <hostname on a domain in your Cloudflare account>"
  [ -n "$(local_rpc chain_getBlockHash '[0]')" ] || die "the node does not answer on 127.0.0.1:$RPC_PORT; run install first"
  if ! command -v cloudflared >/dev/null; then
    say "installing cloudflared"
    curl -fsSLo /tmp/cloudflared.deb https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64.deb
    dpkg -i /tmp/cloudflared.deb >/dev/null && rm -f /tmp/cloudflared.deb
  fi
  cloudflared --version | head -n1
  if [ ! -f /root/.cloudflared/cert.pem ]; then
    say "Cloudflare login: open the URL below in your browser and pick the domain of $host"
    cloudflared tunnel login
  fi
  say "tunnel $TUNNEL"
  local id; id=$(cloudflared tunnel list 2>/dev/null | awk -v n="$TUNNEL" '$2==n{print $1}' || true)
  if [ -z "$id" ]; then cloudflared tunnel create "$TUNNEL"; id=$(cloudflared tunnel list 2>/dev/null | awk -v n="$TUNNEL" '$2==n{print $1}' || true); fi
  [ -n "$id" ] && [ -f "/root/.cloudflared/$id.json" ] || die "tunnel $TUNNEL has no credentials file in /root/.cloudflared"
  cloudflared tunnel route dns "$TUNNEL" "$host" || echo "  (DNS route not changed; if it already points elsewhere, fix it in the Cloudflare dashboard)"
  mkdir -p /etc/cloudflared
  cat > /etc/cloudflared/config.yml <<EOF
tunnel: $id
credentials-file: /root/.cloudflared/$id.json
ingress:
  - hostname: $host
    service: http://127.0.0.1:$RPC_PORT
  - service: http_status:404
EOF
  [ -f /etc/systemd/system/cloudflared.service ] || cloudflared service install >/dev/null 2>&1
  systemctl enable cloudflared >/dev/null 2>&1; systemctl restart cloudflared
  echo "$host" > "$DIR/hostname"
  say "test https://$host/"
  local g="" i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do g=$(rpc "https://$host/" chain_getBlockHash '[0]' | tr -d '"'); [ -n "$g" ] && break; sleep 10; done
  [ "$g" = "$GENESIS" ] || die "https://$host/ did not answer with the genesis yet (DNS can take a few minutes); rerun: bash $0 status"
  echo "  https://$host/ answers with FLOP Testnet's genesis"
  echo
  echo "Miner (5080 PC):   ./flop-testnet-miner.sh rpc wss://$host"
  echo "Agent (VPS, PM2):  FLOP_RPC_URL=https://$host/ pm2 restart flop-testnet-spend --update-env && pm2 save"
}

cmd_status() {
  say "node $NAME"
  docker ps -a --filter "name=^${NAME}$" --format '  {{.Status}}  {{.Image}}' | sed 's/@sha256:.\{64\}//'
  local h; h=$(local_rpc system_health)
  echo "  health ${h:-no answer}, finalized local $(finalized_number "http://127.0.0.1:$RPC_PORT") / public $(finalized_number "$PUBLIC_RPC")"
  if [ -f "$DIR/hostname" ]; then
    local host; host=$(cat "$DIR/hostname")
    say "tunnel https://$host/"
    echo "  cloudflared $(systemctl is-active cloudflared 2>/dev/null || echo inactive)"
    local g; g=$(rpc "https://$host/" chain_getBlockHash '[0]' | tr -d '"')
    [ "$g" = "$GENESIS" ] && echo "  answers with FLOP Testnet's genesis" || echo "  NOT answering (got '${g:-nothing}')"
  fi
}

cmd_stop() { docker rm -f "$NAME" >/dev/null 2>&1 && echo "removed $NAME (volume $VOLUME kept)" || echo "$NAME was not running"; }

case "${1:-}" in
  install) cmd_install ;;
  tunnel)  shift; cmd_tunnel "${1:-}" ;;
  status)  cmd_status ;;
  stop)    cmd_stop ;;
  version) echo "flop-rpc-node.sh $VERSION" ;;
  *) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
