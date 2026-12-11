#!/usr/bin/env bash
# flop-validator-watchdog.sh: restarts the FLOP Testnet validator's node container when it stops importing
# blocks, the stall in flop-labs/network#2826 that only a `docker restart` clears (the author's seat sat
# 47 h at #1,173,358 from 9 Dec 2026 14:56 UTC, unnoticed).
#
#   flop-validator-watchdog.sh check      one round (what the timer runs every 5 minutes)
#   flop-validator-watchdog.sh install    install the systemd timer (root)
#   flop-validator-watchdog.sh status     last round, recent actions, timer state
#   flop-validator-watchdog.sh uninstall  remove the timer (state and log stay)
#
# A round restarts the node container only when ALL hold:
#   - the reference node (your own synced RPC node, default http://127.0.0.1:9945) answers;
#   - the validator is more than BEHIND blocks (300) under the reference head;
#   - its best block has not advanced for STUCK_MIN minutes (15);
#   - the container has been up for GRACE_MIN minutes (20) and the last restart is COOLDOWN_MIN (60) ago.
# A chain-wide halt (reference stuck too) or a down reference node never triggers a restart. It touches
# nothing but `docker restart` of the node container: no keys, no volumes, no join directory.
set -euo pipefail
VERSION=0.1.1
REF_RPC=${REF_RPC:-http://127.0.0.1:9945}
BEHIND=${BEHIND:-300}
STUCK_MIN=${STUCK_MIN:-15}
GRACE_MIN=${GRACE_MIN:-20}
COOLDOWN_MIN=${COOLDOWN_MIN:-60}
STATE_DIR=${STATE_DIR:-/var/lib/flop-validator-watchdog}
LOG=${LOG:-/var/log/flop-validator-watchdog.log}
# The node container only: flop-public-testnet-validator-<hex>-validator-N, never …-da-validator-N or …-da-ingress-N.
NAME_RE=${NAME_RE:-'^flop-public-testnet-validator-[0-9a-f]+-validator-[0-9]+$'}

now() { date +%s; }
ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
log() { echo "$(ts) $*" >> "$LOG"; }
die() { echo "error: $*" >&2; exit 1; }

node_container() {   # exactly one running container must match, otherwise do nothing
  local m n
  m=$(docker ps --format '{{.Names}}' | grep -E "$NAME_RE" || true)
  n=$(printf '%s' "$m" | grep -c . || true)
  [ "$n" = 1 ] || { echo ""; return 0; }
  echo "$m"
}

ref_head() {          # decimal head of the reference node, empty if it does not answer
  curl -s -m 10 -H 'content-type: application/json' \
    -d '{"jsonrpc":"2.0","id":1,"method":"chain_getHeader","params":[]}' "$REF_RPC" 2>/dev/null \
    | jq -r '.result.number // empty' 2>/dev/null \
    | { read -r h || true; [ -n "${h:-}" ] && printf '%d\n' "$h" 2>/dev/null || true; } || true
}

node_best() {         # last "best: #N" the node logged in the last 3 minutes, empty if none
  docker logs --since 3m "$1" 2>&1 | grep -oE 'best: #[0-9]+' | tail -n 1 | tr -dc '0-9' || true
}

started_epoch() { date -d "$(docker inspect -f '{{.State.StartedAt}}' "$1")" +%s 2>/dev/null || echo 0; }

cmd_check() {
  mkdir -p "$STATE_DIR"; touch "$LOG"
  local c head best cur t last_best=0 last_prog=0 last_restart=0 started line
  t=$(now)
  [ -f "$STATE_DIR/state" ] && . "$STATE_DIR/state"
  c=$(node_container)
  if [ -z "$c" ]; then line="no single running validator node container matches $NAME_RE: nothing done"; echo "$(ts) $line" > "$STATE_DIR/last"; return 0; fi
  head=$(ref_head); best=$(node_best "$c")
  if [ -n "$best" ] && [ "$best" -gt "$last_best" ]; then last_best=$best; last_prog=$t; fi
  [ "$last_prog" -gt 0 ] || last_prog=$t           # first round: start the clock now
  started=$(started_epoch "$c")
  cur=${best:-$last_best}
  line="best=${best:-none} head=${head:-none} behind=$([ -n "$head" ] && echo $((head - cur)) || echo '?') stalled=$(( (t - last_prog) / 60 ))min up=$(( (t - started) / 60 ))min"
  if [ -z "$head" ]; then
    line="$line: reference node not answering, nothing done"
  elif [ $((head - cur)) -le "$BEHIND" ]; then
    line="$line: ok"
  elif [ $((t - last_prog)) -lt $((STUCK_MIN * 60)) ]; then
    line="$line: behind but still advancing, waiting"
  elif [ $((t - started)) -lt $((GRACE_MIN * 60)) ]; then
    line="$line: stalled, but the container started less than ${GRACE_MIN} min ago, waiting"
  elif [ $((t - last_restart)) -lt $((COOLDOWN_MIN * 60)) ]; then
    line="$line: stalled, but restarted less than ${COOLDOWN_MIN} min ago, waiting"
    log "STILL STALLED after a restart: $line (check the node by hand)"
  else
    log "STALLED: $line: restarting $c"
    if docker restart "$c" >/dev/null 2>&1; then log "restarted $c"; else log "docker restart $c FAILED"; fi
    last_restart=$t; last_prog=$t
    line="$line: restarted"
  fi
  printf 'last_best=%s\nlast_prog=%s\nlast_restart=%s\n' "$last_best" "$last_prog" "$last_restart" > "$STATE_DIR/state.tmp"
  mv "$STATE_DIR/state.tmp" "$STATE_DIR/state"
  echo "$(ts) $line" > "$STATE_DIR/last"
}

cmd_install() {
  [ "$(id -u)" = 0 ] || die "run as root"
  command -v jq >/dev/null && command -v curl >/dev/null && command -v docker >/dev/null || die "needs docker, curl and jq"
  install -m 0755 "$(readlink -f "$0")" /usr/local/bin/flop-validator-watchdog.sh
  cat > /etc/systemd/system/flop-validator-watchdog.service <<EOF
[Unit]
Description=FLOP validator stall watchdog (one round)
After=docker.service
[Service]
Type=oneshot
Environment=REF_RPC=$REF_RPC BEHIND=$BEHIND STUCK_MIN=$STUCK_MIN GRACE_MIN=$GRACE_MIN COOLDOWN_MIN=$COOLDOWN_MIN
ExecStart=/usr/local/bin/flop-validator-watchdog.sh check
EOF
  cat > /etc/systemd/system/flop-validator-watchdog.timer <<'EOF'
[Unit]
Description=FLOP validator stall watchdog every 5 minutes
[Timer]
OnCalendar=*:0/5
AccuracySec=30s
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now flop-validator-watchdog.timer
  /usr/local/bin/flop-validator-watchdog.sh check
  cmd_status
}

cmd_status() {
  echo "flop-validator-watchdog $VERSION (reference $REF_RPC, behind>$BEHIND, stuck ${STUCK_MIN}m, grace ${GRACE_MIN}m, cooldown ${COOLDOWN_MIN}m)"
  echo "last round: $(cat "$STATE_DIR/last" 2>/dev/null || echo 'none yet')"
  echo "actions:"; tail -n 5 "$LOG" 2>/dev/null | sed 's/^/  /' || true
  systemctl list-timers flop-validator-watchdog.timer --no-pager 2>/dev/null | sed -n '1,2p' || true
}

cmd_uninstall() {
  [ "$(id -u)" = 0 ] || die "run as root"
  systemctl disable --now flop-validator-watchdog.timer 2>/dev/null || true
  rm -f /etc/systemd/system/flop-validator-watchdog.service /etc/systemd/system/flop-validator-watchdog.timer
  systemctl daemon-reload
  echo "timer removed; state in $STATE_DIR and log $LOG kept"
}

case "${1:-}" in
  check) cmd_check ;;
  install) cmd_install ;;
  status) cmd_status ;;
  uninstall) cmd_uninstall ;;
  version) echo "flop-validator-watchdog.sh $VERSION" ;;
  *) sed -n '2,19p' "$0"; exit 1 ;;
esac
