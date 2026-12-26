## State

- Phase 0 location/auth reporting: DONE — whenInUse one-shots, auth/boot/failure diagnostics, background location indicator.
- Phase 1 CI version offset: DONE — `VERSION_OFFSET=100`, monotonic stamped Android `versionCode`/`version.txt`; latest published Android `version.txt` confirmed `485` (>328).
- Phase 2 relay lifetime/readiness: DONE — `stopWithTask=false`, boot/package-replaced restore, WebView-independent ready, buffered pushes, foreground type `connectedDevice|dataSync` with mask logged and exposed on `/health`.
- Phase 3 keylog capture and health: DONE — server retains `kbSeenAt/kbFull/kbInserts/kbLastStatus/kbHost`; `/health.keylog` state ordering; iOS fetches state and reports `HealthMon.fail(.keylog, state)`; dashboard row/guidance; keyboard beacon includes host/full; flush uses `guard full`; dashboard render errors isolated via `safe`/`__renderErrs`. Capture-first: `KeyboardLogCore.preferCapture = true`; inserts are appended even when the document context is stale, so duplicates and spurious `⌫` are expected until a device session validates capture quality; `kb cap n=` is beaconed every 20th append.
- Phase 4 clips/LocWatch: DONE — loc burst start/done/drop beacons; `/health.clips { bursts,lastBytes,lastDurMs,dropped,lastAt }`; iOS clip monitor fails on 0-byte done or two drops without done; dashboard shows last duration/size beside clip toggle.
- Phase 5 screenTime/keyboard/foreground: DONE (code/gates) — Screen Time returns `Screen Time needs entitlement` in Permissions and dashboard row; keyboard clears shift after one inserted character and persists shift/numeric via `UserDefaults.standard`; Android permissions/manifest use `connectedDevice|dataSync`, mask logged/exposed on `/health`, smoke asserts both types and nonzero mask.
- Phase 6 signed IPA per-appex profiles: BLOCKED on portal/CI material — workflow expects explicit app/keyboard/screen profiles and App Groups entitlements; no validated new signed IPA published; app-only strip path not made default.
- Phase 7 device probes/closeout: ABSENT — no physical iPhone/ADB available; merge/flip deferred.

## Deferred

- Signed IPA positive CI run and installation require the three per-bundle profiles plus App Group `group.f0f60c3925d8a7e3.2` on all three App IDs.
- Strict `/mqtt` flip waits until the new IPA is installed and `mqttUnauthed` reads `0`.
- Merge `audit/pass-3` into `main` and Pages refresh wait for device probes; refresh `docs/Life360-signed.ipa` only if app-only is kept.
- Follow-up after a device session shows the capture-first rate is sound: flip `KeyboardLogCore.preferCapture` to `false` to re-enable duplicate suppression.
- APNs remains the only wake path when the Android process is gone; both-sides call audio remains limited.

## Caveats that will bite

- The keyboard extension is pinned to the hardcoded `Config.relayHost`; a dashboard host change will not reach it until the keyboard profile is explicit.
- `dataSync` foreground type gets a six-hour daily cap once targetSdk reaches 34.
- IPA expiry is 2027-10-03.
- `Modules.dumpKeylogBacklog()` is inert without an app group; keyboard retry backoff is the only drain path.
- `SyncAppOnly` means extensions are absent in an app-only build.
- Capture-first (`preferCapture=true`) intentionally permits duplicate inserts and spurious `⌫`; use `kb cap n=` and device evidence before switching it false.
- The Android process must stay alive for the iPhone to have a route.

## Device verification, in order

1. Background 60 s, hit `/health`: HTTP 200 throughout, no `what` in `/diag` — ABSENT (no device).
2. Two disarm/arm cycles: no `2003329396` — ABSENT (no device).
3. Select `sync Keys`, allow Full Access, type into a real field: `kb insert n=` and `kb cap n=` increment, `kb_last_status` 200, keylog state `ok`; capture-first duplicates/spurious `⌫` are acceptable until the rate is validated — ABSENT (no device).
4. Airplane mode 90 s: `loc burst done` with `bytes > 0`, `net-` clip uploads after reconnect with duration matching sample count — ABSENT (no device).

## Probe commands

```bash
curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $VIEWER" http://127.0.0.1:8080/health
curl -s -H "Authorization: Bearer $VIEWER" http://127.0.0.1:8080/health
curl -s -H "Authorization: Bearer $VIEWER" http://127.0.0.1:8080/diag | tail -20
```
