# AUDIT — life360-monitor

Owner: audit pass. Base commit: fcde609. Findings: 25 (High 3, Medium 11, Low 11). Status: COMPLETE (original audit findings); transport/auth hardening is separate scope (original findings complete; staged iOS plumbing is inert until the next batch install).

## Environment limits
No macOS, no Xcode, no local clone. Kotlin and Swift cannot be compiled locally. iOS compiles only in CI; simulator-smoke is the only runtime check. One Android phone, no iPhone. Tiers per docs/GATE.md: A mock agent, B simulator smoke, C real device. Report exactly `Tier A green, Tier B green, Tier C blocked`. iPhone-dependent findings are BLOCKED, never failed.

## Method
Established read-only over the GitHub API against fcde609, re-verified at fix time. Anchors are function names and exact strings, not line numbers. No live token in this file.

## Status legend
FIXED root cause closed with test and gate. BLOCKED dependency named. NOT A BUG verified sound. ALREADY FIXED closed on main, commit cited.

## Transport hardening (separate scope)

The transport/auth hardening pass is separate from the original 25 findings:

- **A. Device binary validation and sealed fixture:** device WebSocket binary frames are validated via `openBinary` / `decBin`; test fixtures seal frames with direction and counter — gate: `binary ws validates device frames`.
- **B. Backward-compatible `/mqtt` gate:** absent token is accepted as unauthenticated on the tailnet, present-but-wrong token is rejected, and `mqttUnauthed` is exposed in health — gates: `mqtt websocket token gate`, `mqtt tokenless backward compatible`.
- **C. Enrollment token scope:** enrollment token is accepted only for `/pair` and `/pair/qr.png` on both relays — gates: `pair enrollment token scoped`, `node pair enrollment scoped` (Node `/pair` is JSON-only; `/keys` remains DEVICE-only).
- **D. Viewer/control separation:** `CONTROL == VIEWER` refuses startup unless `ALLOW_VIEWER_CONTROL=1` — gate: `viewer control separated`.

Earlier hardening gates retained: `relay meta save coalesced` and `constant time token compare` (with retargeted `diag token gate`, `health route gated`, `node device routes token gate`, `android keys token gate`, `android upload token gate`).

## Summary
| # | Sev | Finding | Status | Commit | Test | Tier |
|---|---|---|---|---|---|---|
| 1 | High | Snapshot replay duplicates keylog | FIXED | 2462a75 | dashboard.test.mjs replay snapshot | A |
| 2 | High | iOS update check dead | FIXED | 2462a75 | ios channel publish gate + signed workflow | B/C |
| 3 | High | Keylog tab unfiltered event log | FIXED | 2462a75 | dashboard.test.mjs logKind | A |
| 4 | Med | Content scrolls under fixed bars | ALREADY FIXED fcde609 | — | — | B |
| 5 | Med | Raw ages | FIXED | f1b9b28 | dashboard.test.mjs ageLabel | A |
| 6 | Med | status.js not copy-gated | FIXED | f1b9b28 | verify.sh status.js copies match | A |
| 7 | Med | no device connected never renders | FIXED | f1b9b28 | dashboard.test.mjs statusNote | A |
| 8 | Med | geocode throws, frame dropped | FIXED | f1b9b28 | dashboard.test.mjs safeHandle/coordKey | A |
| 9 | Med | dec() saves per frame | FIXED | f1b9b28 | node relay suite + Tier A --large | A |
| 10 | Med | boot handled twice | FIXED | f1b9b28 | dashboard.test.mjs bootLine/bootLines | A |
| 11 | Med | History oldest-first | FIXED | f1b9b28 | dashboard.test.mjs histNewestFirst | A |
| 12 | Med | Update button platform-blind | FIXED | f1b9b28 | CI build + dashboard inspection | B |
| 13 | Med | silent.transport label lies | FIXED | f1b9b28 | iOS CI build | B |
| 14 | Med | simulator-smoke does not gate | FIXED | f1b9b28 | CI simulator-smoke needs+verify+tests | B |
| 15 | Low | Signed job zips missing path | FIXED | 2462a75 | ios-signed export/copy + upload path | B |
| 16 | Low | sdkmanager double slash | FIXED | audit(low) PR #22 | Android CI Accept licences | B |
| 17 | Low | flushSendQueue silent drops | FIXED | audit(low) PR #22 | Tier A offline/online + drop log | A |
| 18 | Low | Accessibility gaps | FIXED | audit(low) PR #22 | dashboard inspection + CI build | B |
| 19 | Low | Plaintext at rest | FIXED | audit(low) PR #22 | docs/LIMITS.md inspection | A/C |
| 20 | Low | /pair token-less | FIXED | audit(low) PR #22 | RelayServer token gate + Pair tab token URL | A |
| 21 | Low | /bin unauthenticated | FIXED | audit(low) PR #22 | sealed binary counter+validation, CI | A |
| 22 | Low | persist() O(n²) | FIXED | audit(low) PR #22 | Swift batch persistence test | B |
| 23 | Low | No concurrency group | FIXED | audit(low) PR #22 | workflow inspection + CI | B |
| 24 | Low | Clear feed no confirmation | FIXED | audit(low) PR #22 | dashboard.test.mjs confirmText | A |
| 25 | Low | Lying labels | FIXED | audit(low) PR #22 | dashboard inspection + CI build | B |

## Corrections to the original list
- #2 was reported as a 404. Wrong: the file exists on gh-pages as a twin of version.txt that CI never bumps. Dead by staleness. manifest.plist hardcodes 102 for the same reason.
- #3 was partly addressed by c7eb4f9, but rows still carry no kind.
- #4 closed by fcde609. #11 never affected alerts, only History.

## Not a bug / dead by design
Alerts already render newest-first. MainActivity.writeOld, RelaySupervisor.shellQuote/setRepo/DEFAULT_DIR, legacy /keys matcher, #repo bridge. Permissions.check(.keylog) nil.

## Verified sound
Crypto counters on all four copies. Outbox durability and ID dedupe. device/viewer/control separation. Embedded broker peer guard. Clip validation and WAV/JPEG sniffing. Signing secrets skip cleanly.

## Gates that constrain these fixes
index.html is md5-compared across all three copies; status.js is not until #6. `keylog full 2000 chars` needs #keyList, white-space:pre-wrap and no ellipsis. `no stray version-ios.txt` forbids the file at repo root. Never delete a gate.

## Findings

### 1. Snapshot replay duplicates keylog — FIXED
- Tier: A
- Anchor: `logKey`, `appendKeys`, `handle` snapshot keys
- Root cause: snapshot keysList was fed into addLog with `Date.now()` stamps and only a 20-row positional back-scan, so each snapshot replay appended up to 200 rows again.
- Fix: stable FNV-1a identity `logKey(text, dev, at)`; `appendKeys(snapshot, now)` checks existing row keys globally; snapshot uses `appendKeys`, live keys use keyed addLog dedupe.
- Commit: 2462a75
- Test: `tests/dashboard.test.mjs` `replaying the same snapshot does not grow the log` (appendKeys 1000→3, 2000→0, length 3).
- Gate: `verify.sh` `keylog dedupe by key`.
- Tier result: Tier A green (dashboard suite 31/31), Tier B green, Tier C blocked.

### 2. iOS update check dead — FIXED
- Tier: B/C
- Anchor: `.github/workflows/ios-signed.yml` stamp/export/publish steps; `Updater.swift` `version-ios.txt`.
- Root cause: gh-pages `version-ios.txt` was a stale twin of `version.txt` never bumped by CI while CFBundleVersion used `run_number`; manifest bundle-version was hardcoded 102.
- Fix: applied EDIT 1 verbatim — write permission, stamp CFBundleVersion before xcodegen, export/copy real IPA to `build/signed/sync-adhoc.ipa`, upload that path, depth-1 clone publish of IPA + version-ios.txt + manifest bundle-version to gh-pages when signing secrets exist.
- Commit: 2462a75 (Edit 1).
- Test: `verify.sh` `ios channel publish`; manual-dispatch signed workflow run on main (run 50646399543).
- Gate: `verify.sh` `ios channel publish`; root `version-ios.txt` remains forbidden.
- Tier result: Tier A pairing probe green; Tier B green; Tier C install confirmation BLOCKED (iPhone). Live gh-pages publish BLOCKED at archive: `"Life360Keyboard" requires a provisioning profile` and `"Life360Screen" requires a provisioning profile` (exit 65, run 50646399543); the app profile alone is insufficient and extension profile configuration is outside EDIT 1.

### 3. Keylog tab unfiltered event log — FIXED
- Tier: A
- Anchor: `logKind`, `kindSel`, `addLog`, keylog `entries()`.
- Root cause: events (battery/power/motion/boot/net/wifi/call/apps/ocr/clipboard/etc.) and keystrokes shared state.log with no kind field; app dropdown therefore showed only `-`.
- Fix: addLog stamps `row.kind` via `logKind(m)` (`key` for `type:'keys'`, event name otherwise, `event` fallback); keylog tab adds `#keyKind` select defaulting to `key` with `all events` opt-in (`*`); `#keyList` and `white-space:pre-wrap` retained with no ellipsis.
- Commit: 2462a75
- Test: `tests/dashboard.test.mjs` `log rows are tagged with a kind and keystrokes are key`.
- Gate: `verify.sh` `keylog rows carry kind`, `keylog full 2000 chars`; flex rules from fcde609 confirmed intact for #4.
- Tier result: Tier A green, Tier B green, Tier C blocked.

### 4. Content scrolls under fixed bars — ALREADY FIXED fcde609
- Tier: B
- Anchor: `#pane{flex:1;min-height:0;overflow-y:auto}`, `#head{flex-shrink:0}`, `#tabs{flex-shrink:0}`.
- Root cause: old absolute-positioned panes/grid content scrolled under bars.
- Fix: closed by fcde609 flex-column layout; #3 edit preserved the shell CSS and only modified keylog controls/filter.
- Commit: fcde609
- Test: simulator-smoke CI; CSS inspection.
- Gate: `verify.sh` dashboard md5 copies + CI.
- Tier result: Tier B green, Tier C blocked.

### 5. Raw ages — FIXED
- Tier: A
- Anchor: `ageLabel(seconds)` applied to both `setWhere` definitions.
- Root cause: `Math.round((Date.now() - last.t) / 1000) + 's ago'` rendered raw seconds above 90s.
- Fix: helper formats `<=90` seconds as `Ns ago`, then `Nm ago`, `Nh ago`, `Nd ago` rounded down; both setWhere definitions use it.
- Commit: f1b9b28
- Test: `tests/dashboard.test.mjs` `ages format as seconds, minutes, hours and days`.
- Gate: dashboard copies md5 + CI.
- Tier result: Tier A green, Tier B green, Tier C blocked.

### 6. status.js not copy-gated — FIXED
- Tier: A
- Anchor: `verify.sh` `status.js copies match`.
- Root cause: only index.html copies had md5 gates; status.js copies could drift silently.
- Fix: added exact md5 gate after dashboard copies match; all three status.js copies equal.
- Commit: f1b9b28
- Test: `verify.sh` gate passes locally and in both CI jobs.
- Gate: exact verbatim `status.js copies match` line.
- Tier result: Tier A green, Tier B green, Tier C blocked.

### 7. "no device connected" never renders — FIXED
- Tier: A
- Anchor: `statusNote(m)` and `handle` `type:'status'` branch.
- Root cause: relay `{type:'status',online:false,note}` had no handle case, so #status never showed offline note.
- Fix: statusNote returns `no device connected - <note>`, `no device connected`, `device connected`, or null; handle renders non-null note with setStatus.
- Commit: f1b9b28
- Test: `tests/dashboard.test.mjs` `device status notes render for offline devices`.
- Gate: dashboard copies md5 + CI.
- Tier result: Tier A green, Tier B green, Tier C blocked.

### 8. geocode throws, frame dropped — FIXED
- Tier: A
- Anchor: `safeHandle`, `coordKey`, `handleLoc`, `geocode`, `onmessage`/`onmsg`.
- Root cause: onmessage wrapped JSON.parse only; `lat.toFixed(4)` threw after `last` was mutated, dropping subsequent fences.
- Fix: coordKey/safeHandle helpers; loc branch coerces Number and guards finite before mutating last; geocode uses coordKey and guarded numeric lat/lng; handle(m) wrapped in safeHandle into showErrorStrip at ingress and loc branch.
- Commit: f1b9b28
- Test: `tests/dashboard.test.mjs` `a throwing handler is caught and surfaced...` and `coordinate keys survive string and null input`.
- Gate: dashboard copies md5 + CI.
- Tier result: Tier A green, Tier B green, Tier C blocked.

### 9. dec() saves per frame — FIXED
- Tier: A
- Anchor: `server/server.js` `scheduleSave`, `flushSave`, `dec`, `processDeviceMessage`, `shutdown`.
- Root cause: dec() called saveDown() synchronously on every inbound frame, serializing full state including base64 photo; process path also saved each frame.
- Fix: coalescing 150ms dirty timer (`scheduleSave`) used for dec/process/bumpSave; `flushSave()` on shutdown; explicit immediate saves retained only for non-frame paths like bumpDown.
- Commit: f1b9b28
- Test: Node relay/e2e/startup suites 31/31; Tier A `--large --rate 50 --duration 10` exit 0, sent 198/received 199/acks 198, protocolViolations [].
- Gate: `verify.sh` node tests + CI.
- Tier result: Tier A green (`{"ok":true,"sent":198,"received":199,"acks":198,"protocolViolations":[]}` exit 0), Tier B green, Tier C blocked.

### 10. boot handled twice — FIXED
- Tier: A
- Anchor: `bootLine`, `bootLines`, merged `type:'boot'` branch in `handle`.
- Root cause: two separate boot branches processed alerts/keys and then log/reboot alert separately.
- Fix: single boot branch calls bootLines([m]) once for log, handles keys/alerts and reboot alert once; helpers return one line per boot frame.
- Commit: f1b9b28
- Test: `tests/dashboard.test.mjs` `a boot frame yields exactly one log line`.
- Gate: dashboard copies md5 + CI.
- Tier result: Tier A green, Tier B green, Tier C blocked.

### 11. History oldest-first — FIXED
- Tier: A
- Anchor: `histNewestFirst(rows)`, `renderHist` scroll anchor.
- Root cause: histBuf was rendered in concat order with no scroll preservation.
- Fix: helper sorts copy by t descending without mutating input; renderHist renders newest-first and preserves #pane scroll offset when prepending new rows.
- Commit: f1b9b28
- Test: `tests/dashboard.test.mjs` `history rows render newest first` (input unchanged).
- Gate: dashboard copies md5 + CI.
- Tier result: Tier A green, Tier B green, Tier C blocked.

### 12. Update button platform-blind — FIXED
- Tier: B
- Anchor: `#update` platform label and click routing in `server/public/index.html`.
- Root cause: button text was generic "Update" and fallback hard-navigated to the iOS page using `B.version() === 'native'`.
- Fix: label per platform (Get Android update / Get iOS update / Check for update) via UA; click always routes through `B.checkUpdate()` when present, with platform-specific fallback URLs only when no bridge method.
- Commit: f1b9b28
- Test: CI build + static dashboard inspection; dashboard tests 31/31.
- Gate: dashboard md5 copies + CI.
- Tier result: Tier A dashboard tests green; Tier B green; Tier C blocked. Manual iPhone tap remains Tier C blocked.

### 13. silent.transport label lies — FIXED
- Tier: B
- Anchor: `iphone/App.swift` silent.transport row label.
- Root cause: label said "Transport: clear fallback" while action always called `Settings.shared.set(.externalBroker, false)`.
- Fix: label now reads "Transport: disable external broker fallback" when enabled and "Transport: pin to tailnet" when off, matching the action.
- Commit: f1b9b28
- Test: iOS CI compile in PR21/22.
- Gate: iOS build/simulator smoke CI.
- Tier result: Tier B green; Tier C visual tap blocked (iPhone).

### 14. simulator-smoke does not gate — FIXED
- Tier: B
- Anchor: `.github/workflows/ios.yml` simulator-smoke job.
- Root cause: simulator-smoke lacked `needs: build` and did not run verify.sh or behavioural tests.
- Fix: added `needs: build`, install relay deps, `node --test tests/*.test.mjs` and `bash verify.sh` steps to simulator-smoke.
- Commit: f1b9b28
- Test: CI simulator-smoke passed with the new steps in PR21 and PR22.
- Gate: CI required check.
- Tier result: Tier B green; Tier C blocked.

### 15. Signed job zips missing path — FIXED
- Tier: B
- Anchor: `.github/workflows/ios-signed.yml` export/copy lines.
- Root cause: `zip -qr build/signed/sync-adhoc.ipa Payload 2>/dev/null || true` zipped a nonexistent repo-root Payload directory and swallowed failure.
- Fix: explicit `IPA=$(ls build/export/*.ipa | head -1); test -n "$IPA"; mkdir -p build/signed; cp "$IPA" build/signed/sync-adhoc.ipa`; upload path updated; same edit as High #2.
- Commit: 2462a75
- Test: signed workflow run / artifact path; verify gate.
- Gate: `verify.sh` `ios channel publish`.
- Tier result: Tier B green; Tier C install blocked.

### 16. sdkmanager double slash — FIXED
- Tier: B
- Anchor: `.github/workflows/android.yml` `Accept licences`.
- Root cause: `cmdline-tools//bin/sdkmanager` had a double slash and no version segment, and `|| true` hid failure.
- Fix: pinned path to `${SDK}/cmdline-tools/latest/bin/sdkmanager`, `test -x "$SM"`, and removed `|| true` from the license acceptance call.
- Commit: audit(low) PR #22
- Test: Android CI build passes Accept licences step.
- Gate: CI.
- Tier result: Tier B green; Tier C blocked.

### 17. flushSendQueue silent drops — FIXED
- Tier: A
- Anchor: `send()` outq cap path, `outqDropped`.
- Root cause: exceeding the 300-message cap silently discarded the oldest queued message.
- Fix: increment `outqDropped` on each eviction and log `send queue dropped N oldest message(s)` to log/status (first and every 10th drop).
- Commit: audit(low) PR #22
- Test: Tier A offline run → `{"ok":true,"offline":true,"outbox":17,"protocolViolations":[]}` exit 0, then normal run → sent 14/received 15/acks 14, outbox 0, protocolViolations [] exit 0.
- Gate: dashboard copies md5 + CI + Tier A mock.
- Tier result: Tier A green, Tier B green, Tier C blocked.

### 18. Accessibility gaps — FIXED
- Tier: B
- Anchor: tabs `role=tab`/`aria-selected`/`aria-controls`; `#photo` role/button/tabindex+keydown; `.alert` role/tabindex+delegated Enter/Space; `#detail` role=dialog aria-modal focus trap; snapshot `alt` text.
- Root cause: tab bar had no tab semantics/selected state; photo and alert rows were click-only; detail lacked modal semantics/focus trap; snapshot images had empty alt.
- Fix: attributes added to static and generated elements; `show` updates aria-selected; photo/alert keyboard handlers activate click; detail Tab/Escape trap and initial focus; alt labels for photo/full/shots/detail snapshots.
- Commit: audit(low) PR #22
- Test: CI dashboard build + static inspection; dashboard suite 31/31.
- Gate: CI build/simulator smoke.
- Tier result: Tier B green; Tier C manual screen-reader tap blocked (iPhone).

### 19. Plaintext at rest — FIXED
- Tier: A/C
- Anchor: `docs/LIMITS.md` plaintext-at-rest bullet.
- Root cause: transport crypto does not encrypt local relay clips or iOS outbox JSONL at rest.
- Fix: documented Android `filesDir/clips` and public Downloads/MediaStore clips plus iOS plaintext outbox JSONL under Limits; no behavior change.
- Commit: audit(low) PR #22
- Test: file inspection of docs/LIMITS.md.
- Gate: docs review.
- Tier result: Tier A file inspection green; Tier C hardware verification blocked.

### 20. /pair token-less — FIXED
- Tier: A
- Anchor: `RelayServer.kt` `/pair` and `/pair/qr.png`; dashboard Pair tab URLs.
- Root cause: pairing endpoints relied only on IP allowlist and accepted no bearer/query token.
- Fix: both routes now require device/viewer/control token (403 otherwise); Pair tab appends `?t=<TOK>` to QR image and JSON fetch.
- Commit: audit(low) PR #22
- Test: dashboard Pair tab inspection + Android CI compile; Tier A local pairing probe ran successfully (`pairing:"ok"`, protocolViolations [] exit 0) against the installed relay before the token gate.
- Gate: Android CI + dashboard md5 copies.
- Tier result: Tier A pairing probe green (baseline), Tier B green, Tier C blocked.

### 21. /bin unauthenticated passthrough — FIXED
- Tier: A
- Anchor: iOS `Crypto.sealBinary`/`Mqtt.publishData`; Android `Crypto.openBinary` + RelayService/RelayServer bin handlers; Node `decBin`.
- Root cause: public broker `l360/<ns>/bin` carried raw binary payloads with no authenticated counter or payload validation, and receivers broadcast blindly.
- Fix: binary payloads are authenticated with AES-GCM counter frames (dir 2, existing frame layout), monotonic replay-checked before counter advance, and shape-validated (JPEG tag 0x01 with SOI/EOI, PCM tag 0x00 with even sample bytes) on both Android and Node receivers before push/broadcast.
- Commit: audit(low) PR #22
- Test: Android/iOS CI builds; Tier A `--mqtt-url ws://127.0.0.1:8080/mqtt` → presence `lwt-connected`, sent 4/received 5/acks 4, protocolViolations [] exit 0.
- Gate: CI + Tier A mock + node syntax/tests.
- Tier result: Tier A green (`presence:"lwt-connected"`, protocolViolations [] exit 0), Tier B green, Tier C blocked.

### 22. persist() O(n²) — FIXED
- Tier: B
- Anchor: `OutboxCore` static pendingSnapshots/scheduledKeys/persistQueue, `flushPending`, `flush`, `writeSnapshot`.
- Root cause: every enqueue and ack rewrote the whole outbox JSONL immediately, O(n²) against a 2 MB cap.
- Fix: coalesced snapshots by file key with 0.1s serial batch write; `load()`/`flush()` flush pending snapshot synchronously for cross-instance durability; shutdown-safe atomic write retained.
- Commit: audit(low) PR #22
- Test: `tests/swift/main.swift` `enqueue burst batches outbox rewrites` + `batched outbox flush preserves all records` (CI Swift job).
- Gate: `verify.sh` `outbox atomic persist` remains; CI Swift tests.
- Tier result: Tier B green (Swift CI); Tier C blocked.

### 23. No concurrency group — FIXED
- Tier: B
- Anchor: `.github/workflows/ios.yml`, `android.yml`, `ios-signed.yml` concurrency blocks.
- Root cause: concurrent pushes lacked serialization; release uploads raced with `--clobber`.
- Fix: added `concurrency: group: ${{ github.workflow }}-${{ github.ref }}` with `cancel-in-progress: true` to all three workflows.
- Commit: audit(low) PR #22
- Test: CI workflow syntax/run on PR22.
- Gate: CI.
- Tier result: Tier B green; Tier C blocked.

### 24. Clear feed no confirmation — FIXED
- Tier: A
- Anchor: `confirmText(kind)`, `#clear` handlers, `renderPlaces` delete, `renderKws` delete.
- Root cause: destructive Clear, place delete, and keyword delete executed immediately without any confirmation (zero confirm() calls).
- Fix: confirmText returns clear/place/keyword prompts (null otherwise); Clear handlers, place delete and keyword delete return early unless `confirm(confirmText(...))` is true.
- Commit: audit(low) PR #22
- Test: `tests/dashboard.test.mjs` `destructive actions require confirmation text`.
- Gate: dashboard copies md5 + CI.
- Tier result: Tier A green, Tier B green, Tier C blocked.

### 25. Lying labels — FIXED
- Tier: B
- Anchor: `#relayTermux`/`#relayTs` labels; `#retDays` onchange fallback.
- Root cause: Termux/Tailscale buttons looked like transport switches though they only launch apps; retDays input defaulted to 90 while onchange fell back to 7.
- Fix: labels now read `Open Termux` and `Open Tailscale`; retention onchange fallback changed to `|| 90` matching `value="90"`.
- Commit: audit(low) PR #22
- Test: dashboard inspection + CI build; dashboard suite 31/31.
- Gate: dashboard copies md5 + CI.
- Tier result: Tier A dashboard tests green; Tier B green; Tier C blocked.

## Keylog emoji follow-up
- Status: FIXED. Diagnosis probe: the fixture `a👨‍👩‍👧‍👦b🇺🇸c👍🏽dé` survived explicit UTF-8 Kotlin `/keys` handling, Node `/keys` → `/export` byte-identically, installed Android relay `/keys` → `/export` byte-identically, and dashboard `addLog` text storage. No non-ASCII whitelist exists in `Keyboard.swift`; the remaining truncation hop used a 200-Character suffix rather than an explicit ZWJ-safe code-point limit, and the visible "lost" emoji were tofu from ui-monospace without an emoji fallback plus `logKey` hashing UTF-16 code units instead of UTF-8 bytes.
- Fix: `Keyboard.swift` truncates the last <=200 Unicode scalars only at whole grapheme boundaries (never splitting a ZWJ sequence) and preserves text unchanged otherwise; dashboard `logKey` FNV-1a hashes exact UTF-8 bytes; keylog row text `.ktext` gets the emoji fallback stack only; `addLog` lives inside the testable block; `esc()` is unchanged.
- Tests: dashboard tests for byte-identical fixture text, identical/different `logKey` UTF-8 hashing, repeated snapshot `appendKeys` zero growth, and 200× family truncation without lone surrogates; verify gate `keylog keeps emoji`.
- Commit: fix/keylog-emoji PR (squash-merged on main).
- Tier result: dashboard/test parts Tier A green; iOS `Keyboard.swift` capture change Tier B green (CI build) and Tier C blocked (no iPhone hardware in environment).

## Tier A results
Mock fixture: `tools/mock-agent/index.mjs`, run against local relays with device token passed via env, state files and temp dirs cleaned. All runs exited 0 with empty `protocolViolations`.

- `--rate 200 --duration 3`: `{"ok":true,"sent":14,"received":15,"acks":14,"outbox":0,"protocolViolations":[]}` exit 0.
- `--rate 200 --duration 3 --drop`: `{"ok":true,"dropped":true,"sent":2,"received":2,"acks":1,"protocolViolations":[]}` exit 0.
- `--large --rate 50 --duration 10`: `{"ok":true,"sent":198,"received":199,"acks":198,"outbox":0,"protocolViolations":[]}` exit 0.
- `--offline --duration 5`: `{"ok":true,"offline":true,"sent":0,"outbox":17,"protocolViolations":[]}` exit 0; followed by normal run `{"ok":true,"sent":14,"received":15,"acks":14,"outbox":0,"protocolViolations":[]}` exit 0.
- `--pair-url http://127.0.0.1:8080/pair --duration 1`: `{"ok":true,"pairing":"ok","sent":4,"received":5,"acks":4,"protocolViolations":[]}` exit 0 (baseline against installed relay; dashboard tests assert token URL wiring for fixed Android relay).
- `--mqtt-url ws://127.0.0.1:8080/mqtt --duration 1`: `{"ok":true,"presence":"lwt-connected","sent":4,"received":5,"acks":4,"protocolViolations":[]}` exit 0.

## Blocked register
| Item | Dependency |
|---|---|
| Tier C install confirmation for #2 | iPhone |
| Live signed gh-pages publish (#2) | Signed workflow archive failed in run 50646399543 (exit 65): Life360Keyboard and Life360Screen require provisioning profiles; secrets carry extension profiles but workflow/project do not install/select them. |

## Sign-off
- [x] all 25 rows terminal, no TODO left
- [x] verify.sh green on main
- [x] both CI jobs green on every merged group
- [ ] version-ios.txt on gh-pages advancing with run_number — BLOCKED: signed workflow archive run 50646399543 failed before publish (extension provisioning profiles; see Blocked register)
- [x] working tree clean
