#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p android/app/src/main/assets/public
cp dashboard/index.html android/app/src/main/assets/index.html
cp dashboard/index.html android/app/src/main/assets/public/index.html
echo "dashboard copies updated"
