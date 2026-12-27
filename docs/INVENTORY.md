# Component and Data-Path Inventory (main baseline)

Baseline: `main` at `218b449`; verify 278 gates; Node 37/37. Local `swiftc`/`gradle` unavailable.

## iPhone source files

| File | Role / entry points | Persisted keys/files | Queues / caps / fire-and-forget |
|---|---|---|---|
| `Access.swift` | CallKit call start/end, app scan, network/disk probes | none | sends call/apps/net via `Outbox`; public-IP lookup `URLSession.dataTask` fire-and-forget |
| `App.swift` | App init, scene phases, BG refresh, hidden settings/diag/pairing, `Outbox` | `lastCrash`, `cadence`, `lastSync`; app-group defaults | outbox `outbox.jsonl` capped 2,000,000 bytes; ack timer 10 s; retry timer 3 s; BG finish 20 s |
| `Config.swift` | Tokens, relay host/port, topics, app-group access | app-group `relayHost`, `lanHost`, `enrollmentToken` | none |
| `Crypto.swift` | AES-GCM frame seal/open, replay floors | app-group `ctr`, `rctr.<dir>` | removes `outbox.jsonl` on token change |
| `Dev.swift` | Stable device id/label | app-group device id; standard `l360.devlabel` | none |
| `Diag.swift` | In-memory diag ring and relay POST | none | pending 50 lines; ring 500; HTTP POST fire-and-forget |
| `Engine.swift` | Mic gate/clips, location, camera snap/live, speed/geofence | `clips-pending/`, temporary WAV/JPEG, app-group feature/mic settings | pre-roll by clipPreRoll; pending clips 40 files/50 MB; snap timeout 6 s; live watchdog 30 s; location updates continuous + significant; old locate high accuracy 60 s |
| `Hist.swift` | Local event history and shot files | `events.jsonl`, `shots/` | history 2,000,000 bytes; shots keep 40 |
| `Keyboard.swift` | Custom keyboard capture and HTTP `/keys` delivery | standard `kb_pending`, `kb_pending_ids`; app-group `kb_*` diagnostics | pending cap **200 entries with silent `removeFirst`**; batch 20; flush threshold 4; timer 2.5 s; retry 10 s; URLSession callback fire-and-forget except status |
| `Modules.swift` | Boot/battery/power/network/Wi-Fi/photos/contacts/calendar/reminders/health/motion/keylog health | app-group `photoCursor`, `kb_*` | timer 15 s; photo fetch 8; motion events unbounded per callback; many direct/fire-and-forget sends |
| `Mqtt.swift` | MQTT websocket transport, QoS1 publish, reconnect | none | RX buffer cap removed by frame parsing; publish pending timeout 30 s; reconnect backoff |
| `Pairing.swift` | QR scan, relay enrollment | app-group `enrollmentToken` | camera metadata scan; fire-and-forget URL fetch |
| `Relay.swift` | Command dispatch, direct/tracked sends, PCM/photo/frame send | none | 15 s outbox flush timer; direct sends fire-and-forget; outbox tracked |
| `RelayHealth.swift` | Relay watchdog/probe | none | timer 20 s; probe URLSession callback |
| `Screen.swift` | Broadcast extension OCR and frame relay | standard `l360.devid`, `f_ocr` | OCR recent 60 lines; websocket reconnect; fire-and-forget sends |
| `Settings.swift` | Feature toggles, remote settings, permissions/health | app-group `f_*`, schedule/keywords/geofences/VAD/clip/mic settings | health alerts direct; no queue cap |
| `Sock.swift` | Primary websocket transport and send queue | none | socket queue cap 500; tracked sends; reconnect |
| `Tailnet.swift` | Tailnet helper | none | none |
| `TransportCore.swift` | Pure outbox/socket/MQTT cores; recovered location enums | outbox file via caller | outbox byte cap passed by caller; socket queue 500; MQTT pending 65,534 |
| `Updater.swift` | Version metadata fetch and installer open | none | version check URLSession; pending opens itms-services only when active; no install hash on iOS |

## Android app source files

| File | Role / entry points | Persisted keys/files | Queues / caps / fire-and-forget |
|---|---|---|---|
| `BootReceiver.kt` | Starts `RelayService` on `BOOT_COMPLETED` | none | foreground-service start; exceptions swallowed |
| `Crypto.kt` | Device-frame crypto and replay counters | prefs `l360relay` seen/counter state | bounded seen IDs |
| `Discovery.kt` | NSD advertisement | none | start/stop |
| `MainActivity.kt` | WebView dashboard, JS bridge, saves/notifications/updater | prefs `l360` `autoUpdate`, `askedBatt`, `repo` | WebView asset/HTTP origin; drain every 250 ms; no relay stop in `onDestroy`; update launch delayed 8 s |
| `Pairing.kt` | Pairing payload/QR | none | none |
| `RelayCrypto.kt` | Relay frame open/seal | prefs seen IDs | replay window |
| `RelayServer.kt` | NanoWSD relay, HTTP routes, snapshots, keylog/alerts/clips | prefs `l360relay`: `settings`, `meta`, `seenIds`, `clips`, `down` | viewers 32; keys 2,000; alerts 200; diag 200; hist 500; clips 500; clip disk cap setting; ping 20 s; WebView push only |
| `RelayService.kt` | Foreground relay service, MQTT fallback, lifecycle | prefs `l360relay` `toktag`; wake lock | foreground service; server bind retries 12; MQTT reconnect; `webView` static delivery pointer; no independent ready state |
| `RelayState.kt` | KV/seen/clip/meta stores | prefs JSON `seenIds`, `clips`, `meta` | seen IDs 2,000; clips 200; persisted meta arrays |
| `RelaySupervisor.kt` | Tailnet/Termux/relay health polling and restart | prefs `l360` `repo` | poll 15 s; retry/backoff; no explicit relay stop on WebView loss |
| `RetentionWorker.kt` | Periodic clip retention | WorkManager | periodic work |
| `SavePolicy.kt` | Safe filenames/WAV-JPEG validation | Downloads subfolders | path/name validation |
| `Saver.kt` | MediaStore/file save | Downloads `life360` | none |
| `Updater.kt` | Version metadata/APK download/install | none | APK cap 60 MB; version file 64 KB; PackageInstaller; hash check |

## Node relay (`server/server.js`)

Role: device/viewer/control websocket relay, snapshots, keylog/alerts/clips persistence. Persisted `.relay-state.json`, clips directory. Caps: keys 2,000, alerts 200, hist 500, clips 500, seen IDs 2,000, MQTT down queue 100, keylog request 50 lines.

## End-to-end data paths

| Path | Producer | Transport / persistence | Consumer / renderer |
|---|---|---|---|
| Keylog | `Keyboard.swift` capture → HTTP `/keys` | Android/Node relay `keyLines`, `state.keys`/meta keys | dashboard `keys` → `addLog`/Keylog tab |
| Location | `Engine.swift` `CLLocationManager` → `Outbox` loc | encrypted relay → Android/Node `state.gps`/`locations` | dashboard `handleLoc`/map/where |
| Call audio | `Access.swift` CallKit + `Engine.swift` mic/clips | clip upload HTTP / outbox alert | dashboard clips/alerts |
| Mic | `Engine.swift` AVAudioEngine tap | PCM frames via `Relay.sendPCM` / MQTT binary | dashboard `pcm` playback |
| Camera | `Engine.swift` snap/live | photo/jpeg via relay/binary | dashboard photo/live view |
| Alerts | health/modules/geofence/speed | direct or outbox JSON | dashboard `addAlert` |
| Dashboard | `server/public/index.html` | websocket/Android bridge; localStorage/IndexedDB | map, lists, clips, keylog |
| Updater | iOS/Android updater | HTTPS version metadata/APK | installer/UI |
| Relay | Android `RelayServer` / Node server | websocket/MQTT/HTTP | device/viewer clients |

## Hard caps, silent drops, retry loops, fire-and-forget

- `iphone/Keyboard.swift:166` pending keylog cap **200**, silently `removeFirst` oldest.
- `iphone/App.swift:263` outbox cap 2,000,000 bytes; over-cap reported but does not delete unacked records.
- `iphone/TransportCore.swift:255` socket queue cap 500; enqueue rejects when full.
- `iphone/Diag.swift:13,17` diag pending 50, ring 500; oldest silently dropped.
- `iphone/Hist.swift:5,91` history 2,000,000 bytes; trims half when over.
- `iphone/Engine.swift` pending clips 40 files/50 MB; live frame/snap timeouts.
- `iphone/Screen.swift:121` OCR recent 60 lines.
- Android `RelayServer.kt`: keys 2,000; alerts/diag 200; hist 500; clips 500; viewers 32.
- Android `RelayState.kt`: seen IDs 2,000; clips 200.
- Node `server.js`: keys 2,000; alerts 200; hist 500; clips 500; seen IDs 2,000; MQTT down queue 100; keylog request 50 lines.
- Dashboard caps: alerts 200, clips 40, log 400; later IndexedDB hydration/log trim 20,000/5,000/2,000.
- Retry loops: outbox ack 10 s/retry 3 s; socket/MQTT reconnect backoff; keyboard retry 10 s; clip retry 60 s; relay supervisor 15 s; Android server bind retry 12; MQTT reconnect.
- Fire-and-forget: keyboard beacon/flush status callback, diag POST, relay health probe, updater metadata, many direct `Relay.sendJSON` calls, clip upload, access net lookup, pairing fetch.
