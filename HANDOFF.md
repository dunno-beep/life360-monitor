## State

- Phase 0 location auth reporting: DONE — precheck allows whenInUse one-shots, auth changes/failures/boot state are logged, background location indicator is enabled.
- Phase 1 CI version offset: DONE — `VERSION_OFFSET=100` stamps `versionCode` and asset `version.txt`, and publish uses the stamped value with the monotonic guard.
- Phase 2 relay outlives the Activity: DONE — foreground service type mask includes dataSync, `stopWithTask=false`, BootReceiver covers boot/package-replaced, WebView-independent ready state, downlink ring buffers, and task-removal re-arm.
- Phase 3 keylog capture and honest health: DONE — no-app-group path reports honestly, backlog dump guard, 4-deep context history, keyboard retry backoff, server-side line-id dedupe stores.
- Phase 4 clips and relay dedupe: DONE — force capture, sample-derived duration, bounded pending retention, 400 vs transient upload handling, online retry guard, Android key-seen dedupe.
- Phase 5 duplicate declarations: NO-OP — `grep -c 'var histRows' server/public/index.html` is already 1; the duplicate fix required no change.
- Phase 6 auto-record on location loss: DONE — LocWatch core/wiring, cached session tags, force-mode capture, offline/silence/battery/cooldown/hour-cap gates.
- Phase 7 closeout: DONE — verification gates, handoff documentation, CI publication path.

## Deferred

- Strict `/mqtt` flip waits until the new IPA is installed and `mqttUnauthed` reads 0.
- APNs is the only way to wake the iPhone when the Android process is gone.
- App Groups are intentionally not used yet under the current wildcard signing setup and are planned for a future phase; extensions keep their own defaults and post over HTTP for now. Enabling later needs explicit app + extension profiles and App Group entitlements.
- Both-sides call audio remains limited; there is no digital far-end on handset.

## Caveats that will bite

- The keyboard extension is pinned to the hardcoded `Config.relayHost`; a dashboard host change will not reach it until the keyboard profile is explicit.
- `Modules.dumpKeylogBacklog()` is inert without an app group; the keyboard's own retry backoff is the only drain path.
- `dataSync` foreground type gets a six-hour daily cap the day targetSdk reaches 34.
- The Android process must be alive for the iPhone to have a route at all.

## Device verification, in order, each mapping to one phase

1. Backgrounded `/health` stays 200 for 60 s — Phase 2.
2. `/diag` shows no `what` across two disarm cycles; clip seconds > 0 — Phases 0 and 4.
3. A real keyboard insert reaches the server — Phase 3.
4. Airplane mode for 90 s produces a `net-` clip that flushes on reconnect — Phase 6.

## Probe commands

```bash
curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $VIEWER" http://127.0.0.1:8080/health
curl -s -H "Authorization: Bearer $VIEWER" http://127.0.0.1:8080/diag | tail -20
```
