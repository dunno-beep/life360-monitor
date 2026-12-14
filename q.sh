#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
[ -d .git ] || { echo "not a repo"; exit 1; }

P="${1:-}"
if [ -z "$P" ]; then
  P=$(ls patches/*.sh 2>/dev/null | head -1 || true)
  [ -n "$P" ] || { echo "no patches pending"; exit 0; }
fi
[ -f "$P" ] || { echo "no such patch: $P"; exit 1; }
git diff --quiet || { echo "tree dirty - commit or stash first"; exit 1; }

MSG=$(sed -n 's/^# msg: //p' "$P" | head -1)
MSG=${MSG:-"patch $(basename "$P" .sh)"}

echo "== apply $P"
bash "$P"
echo "== sync"
bash build.sh
echo "== verify"
bash verify.sh
echo "== commit"
git add -A
git commit -qm "$MSG"
mkdir -p patches/done
git mv "$P" "patches/done/$(basename "$P")"
git commit -qm "patch: done $(basename "$P")"
echo "== push"
git push origin main
SHA=$(git rev-parse HEAD)
ID=""
for i in $(seq 1 40); do
  ID=$(gh run list --limit 10 --json databaseId,headSha -q "[.[]|select(.headSha==\"$SHA\")][0].databaseId")
  [ -n "$ID" ] && [ "$ID" != "null" ] && break
  sleep 10
done
[ -n "$ID" ] && [ "$ID" != "null" ] || { echo "no run appeared"; exit 1; }
gh run watch "$ID" --exit-status
