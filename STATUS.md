## git

`git log --oneline -5`

```text
218b449 dashboard: render save bridge results instead of swallowing
51380b4 dashboard: track mic sent acked live timeout and denied states
03dd37f dashboard: tick where line with stale and no-fix states
21e4f21 relay: derive status from socket and emit initial status
4edc3c2 keylog: preserve emoji through capture, hashing and rendering (#23)
```

`git status --short`

```text
```

## marker survival

| Marker | Meaning | Result | Line |
|---|---|---|---|
| `renderDevsOld` | stale device-filter reset guard | PRESENT | 746 |
| `rowfix` | action row wrap fix | PRESENT | 40 |
| `exportT` | export settle timer | PRESENT | 1231 |
| `id="shell"` | panel/tab layout | PRESENT | 1540 |
| `logInner` | virtualized keylog | PRESENT | 1629 |
| `alertShown` | alerts show-more paging | PRESENT | 1685 |
| `indexedDB.open('l360')` | IndexedDB persistence | ABSENT |  |
| `l360-list` | status bar layering | ABSENT |  |
| `pane.lock` | overlay scroll lock | PRESENT | 1777 |
| `pane-history` | separate history panel | PRESENT | 1792 |
| `TZONE` | single-timezone timestamps | PRESENT | 1833 |
| `unhandledrejection` | error surfacing | PRESENT | 1856 |
| `tgtfix` | target checkbox affordance | PRESENT | 1870 |

## verify

```text
ALL GOOD
```

## audit doc

`head -60 docs/AUDIT.md`

```text
# AUDIT — life360-monitor

Owner: audit pass. Base commit: fcde609. Findings: 25 (High 3, Medium 11, Low 11). Status: COMPLETE

## Environment limits
No macOS, no Xcode, no local clone. Kotlin and Swift cannot be compiled locally. iOS compiles only in CI; simulator-smoke is the only runtime check. One Android phone, no iPhone. Tiers per docs/GATE.md: A mock agent, B simulator smoke, C real device. Report exactly `Tier A green, Tier B green, Tier C blocked`. iPhone-dependent findings are BLOCKED, never failed.

## Method
Established read-only over the GitHub API against fcde609, re-verified at fix time. Anchors are function names and exact strings, not line numbers. No live token in this file.

## Status legend
FIXED root cause closed with test and gate. BLOCKED dependency named. NOT A BUG verified sound. ALREADY FIXED closed on main, commit cited.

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
```

## open items

- Dashboard test coverage: `tests/dashboard.test.mjs` covers the dashboard (`server/public/index.html`, `renderClips`, `renderLog`, `applySettings`, keylog/toggles).
- Other files under `tests/` do not directly cover the dashboard: `tests/relay.test.mjs` (relay protocol/keylog endpoint), `tests/e2e.test.mjs` (relay/device/viewer protocol), `tests/startup.test.mjs` (relay startup), `tests/mojibake.test.mjs` (text repair), `tests/swift/main.swift` (Swift transport/keylog cores).
- `tools/android-smoke.mjs`: ABSENT on `origin/main`; it does not exercise the panel tabs or the keylog pane.
