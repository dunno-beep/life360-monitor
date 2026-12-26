# Master runbook

## Constraints
- No iPhone. iOS edits already staged stay inert. Nothing added may require a new iOS build.
- CI is the only Android compiler.
- `index.html` and `status.js` are md5-gated across three copies — run `./build.sh` after touching them.
- Exactly one `versionCode` bump, at the very end.

## Process
1. Read before editing.
2. List blast radius before the first edit: call sites, clients, gates, tests, docs, duplicates. Server changes needing a device change must be stated out loud.
3. One step at a time; acceptance after each; no next step until green.
4. Acceptance is behaviour proven by a harness you run. Where a gate asserts a string, break the behaviour, confirm FAIL, restore, confirm green.
5. Never delete a gate — retarget, same route scope, same token set.
6. Never relax a test to match broken output.
7. Fix only what your change broke.
8. Covert-surface line per step: unaffected, or the affected row and why it is acceptable.

## Acceptance
- A1 `node --test tests/*.test.mjs` — fail 0
- A2 `./verify.sh` — ALL GOOD
- A3 `./build.sh` — synced 3 copies
- A4 protocol changes: run `tools/mock-agent/index.mjs` against a relay on PORT=18080 with throwaway tokens; assert exit 0 and `protocolViolations: []`

## Steps
- **A — dashboard correctness:** UTF-8-safe export base64; `detailCopy` promise handling and textarea fallback; missing/zero alert timestamps use receive time; `renderShots` honors device filter; drop dead `#log`/`#logHead` PANELS entries; restore OSM attribution and map zoom.
- **B — keylog render cost:** append only new head rows when filter, kind, app, and scroll are unchanged; full rebuild otherwise.
- **C — counter commit coalescing:** shared 500 ms timer for counter commits, synchronous flush on shutdown, `saveSeenIds` remains immediate.
- **D — node `/pair` parity:** JSON `/pair`, enrollment token scoped to `/pair` and `/pair/qr.png` only, three-token gate elsewhere.
- **E — docs:** `docs/LIMITS.md`, new `docs/RUNBOOK.md`, and corrected `docs/AUDIT.md` status.

## iOS covert surface
- Every iOS change is covert-critical. Every Android-relay change matters only where it alters protocol, tokens, timing, or payload shape the iPhone must satisfy.
- Prefer a server-side compatibility shim over an iOS rebuild; the lenient `/mqtt` gate is the model.
- Batch iOS changes and deploy once; one install per batch, never bump `CFBundleVersion` per commit.
- Never let a relay gate land that the deployed iOS build cannot satisfy. Reinstall is observable (update prompt, app open); note it in the report.

## Fail-safes
No unbounded timer or retry; no new permission, dialog, channel, or badge; foreground notification text, importance, and cadence unchanged; mic off unless a mode is active; camera closed outside live; clipboard interval unchanged; failures silent; nothing new outside app-private storage; APK size delta called out; one bump total.

## Self-heal and hard stops
- Tagged-frame timeout -> fixture unsealed.
- verify FAIL naming old literal -> retarget and negative-test.
- Gate matching anywhere -> route-anchored grep.
- Conflict markers -> resolve, A3, A1-A2.
- Copies differ -> A3.
- Same check fails twice after two distinct fixes -> stop and report.
- Failure in untouched code, two defensible behaviours with no brief decision, need to weaken a test/delete a gate, or server gate unsatisfiable by deployed iOS -> stop.
- Syntax error in your own code -> fix; in untouched code -> stop.
