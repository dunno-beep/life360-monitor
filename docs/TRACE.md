# Pipeline Hop Traces (main baseline)

Verdicts: **intact**, **degraded**, **broken**, **unproven**. Line references are from `main` at `218b449`.

## Keylog

| # | Hop | Verdict | Evidence / reverse consumer |
|---|---|---|---|
| K1 | Keyboard edits captured from `documentContextBeforeInput` | degraded | `iphone/Keyboard.swift:155`; whole-context snapshots, not durable per-edit/session records; empty/nil context edits lost. Consumer: pending queue. |
| K2 | Pending queue persisted | broken | `iphone/Keyboard.swift:166-169` silently evicts oldest above 200; `:185-186` writes lines and IDs separately. Consumer: `/keys` batch. |
| K3 | Flush/batch/retry | degraded | `iphone/Keyboard.swift:174` 2.5 s timer, `:191` 10 s retry, `:205` batch 20; termination/offline can leave unflushed entries. Consumer: relay `/keys`. |
| K4 | HTTP delivery and ack | degraded | `iphone/Keyboard.swift:219` URLSession callback only checks status; no request-generation guard beyond `sending`; callback can remove a different batch after restart/race. Consumer: relay `keyLines`. |
| K5 | Relay stores/forwards lines | degraded | Android `RelayServer.kt:204-207`; Node `server.js` keylog path. IDs dedupe retries, but stored snapshot loses per-edit chronology/identity in main. Consumer: dashboard. |
| K6 | Dashboard keylog rows | broken | `server/public/index.html` uses `logKey(text,dev,at)` and insertion order; identical edits in one batch can collapse; no capture-time sort. Consumer: Keylog tab. |
| K7 | Keylog tab rendering | degraded | `server/public/index.html` Keylog IIFE; default `kind=key` is correct, but ordering/dedupe depends on K6. Consumer: user. |

## Location

| # | Hop | Verdict | Evidence / reverse consumer |
|---|---|---|---|
| L1 | Continuous/significant location updates | intact | `iphone/Engine.swift:686-692`; base cadence started. Consumer: `didUpdateLocations`. |
| L2 | Explicit Locate high-accuracy request | degraded | `iphone/Engine.swift:755-762` sets best accuracy and restores after 60 s; not a one-shot `requestLocation`, no timeout diagnostic. Consumer: dashboard Locate. |
| L3 | Fix timestamp / queued delivery | degraded | `iphone/Engine.swift:706` sends `Date()` at delivery, not CLLocation timestamp; delayed outbox fixes can look newer than capture. Consumer: relay/dashboard. |
| L4 | Dashboard current-fix state | broken | `server/public/index.html:176` global `last`; `:889` `handleLoc` overwrites it for any device. Consumer: map/where/recentre. |
| L5 | Reverse geocode | broken | `server/public/index.html:806` callback calls `setWhere` without coordinate/generation validation; late home response can label newer work. Consumer: where line. |
| L6 | Geofence state | broken | `server/public/index.html:790` one `p.inside` boolean shared by all devices; cross-device fixes cause false arrivals/departures. Consumer: alerts. |
| L7 | Device selection | broken | `server/public/index.html:1211` only filters alerts/log/clips; map/where still use global `last`. Consumer: map/where. |

## Call audio

| # | Hop | Verdict | Evidence / reverse consumer |
|---|---|---|---|
| C1 | CallKit start/end events | degraded | `iphone/Access.swift:15-39`; duplicate events not reconciled. Consumer: mic/clips. |
| C2 | Mic session during call | unproven | `iphone/Engine.swift` mic start/stop; no pure call-audio suppression/recovery state in main. Consumer: relay PCM. |
| C3 | Call recording/clips | broken | main has no call-scoped recording recovery or local-only labelling. Consumer: dashboard clips. |
| C4 | Clip upload/retry | degraded | `iphone/Engine.swift:360` upload callback; pending clips retry timer. Consumer: relay clips. |

## Microphone

| # | Hop | Verdict | Evidence / reverse consumer |
|---|---|---|---|
| M1 | AVAudioEngine tap/start | degraded | `iphone/Engine.swift:486-603`; session teardown paths can leave state/route unverified. Consumer: PCM. |
| M2 | PCM send | intact/degraded | `iphone/Relay.swift:147` direct send; no delivery acknowledgement for live stream. Consumer: dashboard. |
| M3 | Dashboard playback | unproven | `server/public/index.html` AudioContext path; hardware speaker/route not testable here. Consumer: speakers. |

## Camera / live video

| # | Hop | Verdict | Evidence / reverse consumer |
|---|---|---|---|
| V1 | Snap capture | degraded | `iphone/Engine.swift:884-913`; snap timeout/stop paths; single-file guarantee unproven. Consumer: photo relay. |
| V2 | Live frames | degraded | `iphone/Engine.swift:818-852`; watchdog/drop recovery not proven. Consumer: dashboard. |
| V3 | Dashboard photo/frame render | intact/degraded | `server/public/index.html` photo/jpeg handlers; stale/live state not fully verified. Consumer: viewer. |

## Alerts / history

| # | Hop | Verdict | Evidence / reverse consumer |
|---|---|---|---|
| A1 | Alert production | degraded | `iphone/Settings.swift:209`, `Modules.swift`, `Engine.swift`; direct sends can be fire-and-forget. Consumer: relay. |
| A2 | Relay alert store | degraded | Android `RelayServer.kt:214`, Node `server.js`; cap 200, insertion order varies. Consumer: dashboard. |
| A3 | Dashboard alert dedupe/order | degraded | `server/public/index.html` `addAlert`; timestamp/text dedupe can merge distinct edits; newest-first not guaranteed across snapshots. Consumer: Timeline. |

## Dashboard

| # | Hop | Verdict | Evidence / reverse consumer |
|---|---|---|---|
| D1 | WebSocket/bridge receive | degraded | `server/public/index.html` fake `ws` when Android bridge exists; real origin/bridge semantics not unified on main. Consumer: all panes. |
| D2 | Snapshot merge | broken | `server/public/index.html` snapshot keys/hist/clips merge lacks per-entry chronology/identity; location global. Consumer: all panes. |
| D3 | Manual refresh | broken | no Refresh control/flow on main. Consumer: user. |
| D4 | Generated copies | intact | `build.sh` syncs three copies; verify compares them. |

## Updater

| # | Hop | Verdict | Evidence / reverse consumer |
|---|---|---|---|
| U1 | iOS version check | broken | `iphone/Updater.swift` auto-check/open path predates approval freeze; no strict-newer/no-downgrade/hash proof. Consumer: installer. |
| U2 | Android version/APK | broken | `android/.../Updater.kt` old flow; no explicit approval gate/strict-newer/no-downgrade proof in main. Consumer: PackageInstaller. |

## Relay / connection

| # | Hop | Verdict | Evidence / reverse consumer |
|---|---|---|---|
| R1 | Android foreground service start | degraded | `RelayService.kt` starts in `onCreate`; no independent `ready()`/lifecycle contract; BootReceiver exists. Consumer: iPhone/device clients. |
| R2 | WebView relationship | broken | `MainActivity.kt` owns `RelayService.webView`; early HTTP load can fall back to asset; no explicit transport-ready vs WebView-attached state. Consumer: dashboard only; relay listener should be independent. |
| R3 | Device/viewer websocket | intact/degraded | `RelayServer.kt` token gates, replay counters; Tailscale reachability unproven. Consumer: iPhone/dashboard. |
| R4 | Node relay | intact/degraded | `server/server.js`; caps/dedupe present; not the reported Android relay path. |
