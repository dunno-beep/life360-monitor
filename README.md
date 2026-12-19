# sync / synci

iOS agent (`sync`) -> relay on Android (`synci`, or Termux fallback) -> dashboard in a WebView.
The GitHub repository remains `life360-monitor`; bundle ID and applicationId are unchanged.

## Paths
- iPhone: publishes over plain `ws` to the relay (embedded MQTT-over-WebSocket at `/mqtt` on `:8080`, plus direct socket).
- Relay: NanoHTTPD `:8080` in `RelayService`, or `server/server.js` under Termux as a fallback.
- Embedded broker: `synci` serves the MQTT fallback in-process at `ws://<relay>:8080/mqtt` by default. The external `broker.emqx.io` fallback is opt-in via the `External broker fallback` setting.
- Dashboard: `file:///android_asset/index.html`, talks over the `Android` JS bridge.

## Crypto
HKDF-SHA256 per message, AES-256-GCM, counter per direction, monotonic replay
guard persisted across restarts. Topics are `l360/<sha256(token)[:24]>/...` on a
public broker. Tokens live in `Config.swift` and `build.gradle.kts`, both
committed — anyone reading the repo can decrypt. Rotate with `configure.sh`.

## Known limits
- No jailbreak on iOS 17.0.1+, so no SMS, call-log numbers, or other app data.
- No push. A force-quit app stays dead until opened.
- Keyboard keylog ships as the `sync Keys` extension and requires user-granted Full Access. Screen OCR ships as the `sync Screen` broadcast extension and must be started manually.
- Screen Time is gated behind `#if canImport(FamilyControls)` and requires Apple's Family Controls entitlement/approval.
- In-app pairing: `synci` exposes pairing JSON and a QR PNG on its Pair dashboard tab and advertises `_sync._tcp` via NSD; `sync` scans the QR via its Pair sheet, browses `_sync._tcp` with NWBrowser, sets the relay host, and shows the 6-digit SAS for comparison.
- v1 transport uses Tailscale-only plain `ws`; in-app TLS pinning is deferred.
- The embedded relay/broker only serves loopback, RFC1918 LAN, link-local, and Tailscale/CGNAT (`100.64.0.0/10`) peers; public internet clients are refused even though the socket listens on all interfaces.
- Clipboard reads fire the paste banner. Interval is 15s.
- Camera and mic show the green and orange dots.

## Files that must stay in sync
`server/public/index.html`, `android/app/src/main/assets/index.html`, and
`android/app/src/main/assets/public/index.html` are three copies of the same
dashboard. `verify.sh` fails if they differ.
