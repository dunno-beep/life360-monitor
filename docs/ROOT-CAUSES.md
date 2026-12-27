# Ranked Root Causes and Fix Plan (main baseline)

Ranking is by blast radius: data loss/incorrect current state first, then reliability, then presentation.

## RC1 — Relay lifecycle had no WebView-independent readiness contract

- Producers: `BootReceiver`, `MainActivity.onCreate`, `RelayService.onCreate/onStartCommand`, `RelayServer.start`.
- Consumers: iPhone device websocket, Android WebView dashboard, `RelaySupervisor`, push delivery.
- Persisted state/keys: none for readiness; `RelayService.webView` static pointer; prefs `l360relay`.
- Broken/degraded hops: R1, R2.
- Tests: pure `RelayLifecycle` JUnit ready-without-WebView and survives-activity-stop; gate that `ready()` does not reference WebView.
- Fix block: add lifecycle state, wire service/activity attach-detach/stop, boot/app-start start; keep WebView as view.

## RC2 — Keylog queue evicts typed text and loses chronology/identity

- Producers: `Keyboard.swift` capture; `KeyboardCore`/pending persistence; relay `/keys`; server/Android key stores.
- Consumers: dashboard keylog rows, export, refresh/snapshot, keyword alerts.
- Persisted: `kb_pending`, `kb_pending_ids`, relay `keys`/`keyIds`/`keyAts`/`keySessions`, dashboard log.
- Broken/degraded hops: K1-K7.
- Tests: >250 offline edits survive termination/restart/retry exactly once; identical messages at different times both retained; capture-time ordering; snapshot replay no duplicate flood; no keyword gating.
- Fix block: durable per-edit/session capture with stable IDs/timestamps, byte-budget/coalescing instead of silent 200-item eviction, relay chronology fields, dashboard capture-time sort/ID dedupe.

## RC3 — Location is global, stale, and geocode races

- Producers: `Engine.swift` location manager/outbox; relay gps/locations; dashboard snapshot/live loc.
- Consumers: map, where line, device selector, geofences, driving alerts, Locate/Refresh.
- Persisted: relay `gps`/`locations`, dashboard localStorage/IndexedDB history.
- Broken/degraded hops: L2-L7.
- Tests: per-device home/work markers/trails; older fix rejected; late home geocode ignored; stale snapshot labelled last-known; diagnostic reasons; one-shot cadence restored.
- Fix block: per-device location book, timestamp rejection, coordinate-keyed geocode validation, explicit diagnostics, high-accuracy one-shot restore.

## RC4 — Call audio state can churn or lose clips

- Producers: `Access.swift` CallKit, `Engine.swift` mic/session, clip writer/uploader.
- Consumers: PCM stream, clips, dashboard labels/playback.
- Persisted: `clips-pending/`, temporary WAV, relay clips.
- Tests: duplicate CallKit events reconciled; recording off causes no session churn; route preserved with recording on; pending WAV recovered before trim.
- Fix block: pure call-audio core, suppression/restore, clip recovery/hash dedupe and local-only labels.

## RC5 — Camera/mic/live teardown and playback are not fully proven

- Producers/consumers: `Engine.swift` snap/live/mic; dashboard playback.
- Tests: snap exactly one file; live drop/reconnect; mic round-trip then call; clean disarm/released session.
- Fix block: single-file snap guard, live watchdog recovery, mic teardown/route restore; hardware remains Tier C.

## RC6 — Dashboard ordering/dedupe/manual refresh and updater correctness

- Producers/consumers: dashboard merge logic, three generated copies, refresh command, updater metadata/install.
- Tests: newest-first/ID dedupe, two refreshes no double insert, same-version rejected, hash mismatch rejected.
- Fix block: capture-time sort/ID dedupe, refresh flow, strict-newer/no-downgrade/hash updater.

## Execution order

1. RC1 relay lifecycle.
2. RC2 keylog durability/chronology.
3. RC3 location correctness.
4. RC4 call audio.
5. RC5 camera/mic/live.
6. RC6 dashboard/updater.
7. Smoke matrix and gates.

Each fix commit must list producers, consumers, persisted formats, and tests in its message. Hardware-only behavior stays labelled unproven/blocked.
