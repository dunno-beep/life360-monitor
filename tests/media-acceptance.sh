#!/usr/bin/env bash
# Repeatable media acceptance suite.
# Default: mock agent (in-process paired-device simulator) + mock relay.
# Real embedded relay: tests/media-acceptance.sh --target real-relay
#   (requires REAL_RELAY_CLASSPATH containing compiled com.synci.app classes + org.json)
# Paired device: tests/media-acceptance.sh --device --agent-url http://HOST:PORT
#   (or set PAIRED_AGENT_URL; agent must expose GET /health and POST /run)
set -u
cd "$(dirname "$0")/.."
exec node tools/media-acceptance.mjs "$@"
