#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
for f in public/index.html public/status.js; do
  cp "server/$f" "android/app/src/main/assets/${f#public/}"
  cp "server/$f" "android/app/src/main/assets/public/${f#public/}"
done
echo "synced 3 copies from server/public"
