#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
cp dashboard/index.html android/app/src/main/assets/index.html
echo "dashboard copy updated"
