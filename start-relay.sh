#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/server"

CFG_TOKEN="$(sed -n 's/.*static let token[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' ../iphone/Config.swift)"
[ -n "$CFG_TOKEN" ] || { echo "FATAL: no token in iphone/Config.swift - run configure.sh"; exit 1; }
if [ -s ../.token ] && [ "$(cat ../.token)" != "$CFG_TOKEN" ]; then
  echo "warn: .token disagrees with Config.swift - using Config.swift"
fi

export DEVICE_TOKEN="$CFG_TOKEN"
export VIEWER_TOKEN="$(cat ../.viewer 2>/dev/null || echo CHANGE_ME_VIEWER)"
export CONTROL_TOKEN="$(cat ../.control 2>/dev/null || echo CHANGE_ME_CONTROL)"
TSIP="$(ip -4 -o addr show 2>/dev/null | awk '$2 ~ /^tailscale/ {print $4}' | cut -d/ -f1 | head -1)"
export HOST="${RELAY_HOST:-${TSIP:-0.0.0.0}}"

[ -d node_modules ] || { [ -f package.json ] || npm init -y >/dev/null 2>&1; npm ci >/dev/null 2>&1 || npm i >/dev/null 2>&1; }

PIDFILE=../.relay.pid
if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null && grep -qa "server.js" "/proc/$(cat "$PIDFILE")/cmdline" 2>/dev/null; then
  echo "relay already running (pid $(cat "$PIDFILE"))"; exit 0
fi

echo "relay on ${HOST}:8080  device=${DEVICE_TOKEN:0:8}…"
command -v termux-wake-lock >/dev/null && termux-wake-lock || true
node server.js &
echo $! > "$PIDFILE"
trap 'kill "$(cat "$PIDFILE")" 2>/dev/null; rm -f "$PIDFILE"' EXIT INT TERM
wait $!
