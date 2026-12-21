# Smoke Matrix (main audit)

Status: PASS = observed locally; BLOCKED = cannot prove in this environment; NOT IMPLEMENTED = fix block not completed.

| Criterion | Status | Evidence |
|---|---|---|
| Cold start with WebView never opened, relay alive at 60 s | BLOCKED | `RelayLifecycle` JUnit tests added; no Gradle/Android device locally and CI cannot run unpushed `main` without a PR/branch |
| 500-entry keylog burst | PASS | `tests/relay.test.mjs` smoke test: 500 entries accepted |
| Restart mid-burst | PASS | Same test closes the viewer and restarts the relay after 200 entries; final snapshot has all 500 keys/ids |
| Offline then reconnect | PASS | Existing encrypted e2e reconnect/replay tests |
| Incoming/outgoing call, recording on/off | BLOCKED | Requires iPhone hardware/CallKit; no local Swift toolchain |
| Snap exactly one file | BLOCKED | Requires iPhone camera plus live app |
| Stream drop and reconnect | BLOCKED | Requires iPhone/Android media path |
| Mic round trip then call | BLOCKED | Requires microphone hardware and audio route |
| Two dashboard refreshes | NOT IMPLEMENTED | Manual Refresh is a later RC6 block on `main` |
| Same-version update rejected | PASS (source) / BLOCKED (runtime) | Android `Updater.kt` uses strict `remote > mine`; hash mismatch path exists. No updater runtime harness or device |
| Hash mismatch rejected | PASS (source) / BLOCKED (runtime) | `Updater.kt` SHA-256 compare throws `hash mismatch`; runtime install not testable here |
| Signed iOS workflow, version > 208, manifest match, both .appex | BLOCKED | `main` push rejected by repository rules; creating a branch/PR is prohibited for this task. No signed dispatch was performed |

## Tier result

Tier A green (Node/verify on the checked-out `main` tree). Tier B partial (Swift/Kotlin sources changed; no local compiler; CI rerun blocked by branch rules). Tier C blocked (physical iPhone/Android/Tailscale/audio/camera).
