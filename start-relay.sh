#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/server"

extract_cfg() {
  sed -n "s/.*static let $1[[:space:]]*=[[:space:]]*\"\([^\"]*\)\".*/\1/p" ../iphone/Config.swift | head -1
}
CFG_TOKEN="$(extract_cfg token)"
CFG_VIEWER="$(extract_cfg viewer)"
CFG_CONTROL="$(extract_cfg control)"
[ -n "$CFG_TOKEN" ] || { echo "FATAL: no token in iphone/Config.swift - run configure.sh"; exit 1; }
[ -n "$CFG_VIEWER" ] || { echo "FATAL: no viewer in iphone/Config.swift - run configure.sh"; exit 1; }
[ -n "$CFG_CONTROL" ] || { echo "FATAL: no control in iphone/Config.swift - run configure.sh"; exit 1; }

warn_stale() {
  local file="$1" canonical="$2" label="$3"
  if [ -s "$file" ] && [ "$(cat "$file")" != "$canonical" ]; then
    echo "warn: $file disagrees with iphone/Config.swift - using $label from Config.swift"
  fi
}
warn_stale ../.token "$CFG_TOKEN" "device token"
warn_stale ../.viewer "$CFG_VIEWER" "viewer token"
warn_stale ../.control "$CFG_CONTROL" "control token"

# Explicit environment overrides win; otherwise Config.swift is the source of truth.
# Stale root .token/.viewer/.control files are never selected for relay auth.
export DEVICE_TOKEN="${DEVICE_TOKEN:-$CFG_TOKEN}"
export VIEWER_TOKEN="${VIEWER_TOKEN:-$CFG_VIEWER}"
export CONTROL_TOKEN="${CONTROL_TOKEN:-$CFG_CONTROL}"
if [ "$CONTROL_TOKEN" = "$VIEWER_TOKEN" ]; then
  echo "WARNING: CONTROL_TOKEN equals VIEWER_TOKEN; viewer would have control. Set ALLOW_VIEWER_CONTROL=1 to allow." >&2
  [ "${ALLOW_VIEWER_CONTROL:-}" = "1" ] || exit 1
fi
TSIP="$(ip -4 -o addr show 2>/dev/null | awk '$2 ~ /^tailscale/ {print $4}' | cut -d/ -f1 | head -1 || true)"
export HOST="${RELAY_HOST:-${HOST:-${TSIP:-0.0.0.0}}}"
export PORT="${PORT:-8080}"

[ -d node_modules ] || { [ -f package.json ] || npm init -y >/dev/null 2>&1; npm ci >/dev/null 2>&1 || npm i >/dev/null 2>&1; }

PIDFILE="${RELAY_PIDFILE:-../.relay.pid}"
if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null && grep -qa "server.js" "/proc/$(cat "$PIDFILE")/cmdline" 2>/dev/null; then
  echo "relay already running (pid $(cat "$PIDFILE"))"; exit 0
fi

echo "relay on ${HOST}:${PORT}  device=${DEVICE_TOKEN:0:8}…"
command -v termux-wake-lock >/dev/null && termux-wake-lock || true
node server.js &
echo $! > "$PIDFILE"
trap 'kill "$(cat "$PIDFILE")" 2>/dev/null; rm -f "$PIDFILE"' EXIT INT TERM
wait $!
