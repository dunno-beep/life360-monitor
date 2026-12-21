# sync / synci

iOS agent (`sync`) -> relay on Android (`synci`, or Termux fallback) -> dashboard in a WebView.
The GitHub repository remains `life360-monitor`; bundle ID and applicationId are unchanged.

## Transport order
1. **Tailscale (primary):** embedded broker on `synci` accepts tailnet + loopback peers; the pairing QR carries the Tailscale MagicDNS name.
2. **External broker fallback:** `broker.emqx.io` over `wss`, opt-in via the setting labelled **"works without Tailscale, third-party broker, slower"**.
3. **LAN same-room:** direct to `RelayService` when discovered via NSD (`_sync._tcp`).
4. **No Tailscale and fallback off:** onboarding blocks with a message instead of pairing into a dead setup (unless a same-room LAN relay is present in the QR).
5. **Future VPS:** `deploy/vps/` contains a documented Mosquitto + relay compose scaffold; it is not wired into the apps.

## Paths
- iPhone: publishes over plain `ws` to the relay (embedded MQTT-over-WebSocket at `/mqtt` on `:8080`, plus direct socket).
- Relay: NanoHTTPD `:8080` in `RelayService`, or `server/server.js` under Termux as a fallback.
- Embedded broker: `synci` serves the MQTT fallback in-process at `ws://<relay>:8080/mqtt` by default. The external `broker.emqx.io` fallback is opt-in via the settings toggle.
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
- **Keyboard keylog refresh limit:** Refresh/`syncNow` posts a Darwin notification so a currently running `sync Keys` extension can flush pending keystrokes immediately. iOS has no public API to launch or wake an inactive, suspended, or terminated keyboard extension, and no App Group is used to share its pending queue. If the extension is not active, Refresh only refreshes the app-side Outbox, location/state, and relay snapshot — it does not flush keylog data. Pending entries stay in the extension's local `UserDefaults`, survive restarts, and flush on the next keyboard activation (and on its retry timer while running).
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


## Distribution and signing

- Primary: TestFlight internal testers. External review is skipped; TestFlight builds expire after 90 days.
- Fallback: sideload with a free Apple ID via AltStore/SideStore (7-day re-sign), or a paid Apple ID if the refresh cadence is inconvenient.
- CI keeps the unsigned archive as the merge gate. `.github/workflows/ios-signed.yml` is a separate optional Lemoncert Ad Hoc signed-IPA workflow; it is **manual-dispatch only** (never burns macOS minutes on push) and skips cleanly when `SIGN_P12_B64`, `SIGN_P12_PASS`, or `SIGN_PROVISION_B64` repo secrets are absent.
- Signing secrets live only in GitHub repository secrets (never committed). Rotation: update the three secrets in repository settings and re-run the signed workflow. One-command rebuild: `gh workflow run ios-signed.yml`.
- Record the Lemoncert certificate/profile expiry dates here before relying on sideloading:
  - cert expiry: TBD
  - profile expiry: TBD
  - profile capabilities to confirm in the Lemoncert account: App Groups, Push, Family Controls. If Family Controls cannot be enabled, Screen Time stays unavailable in v1 (see `docs/LIMITS.md`).
- Bundle IDs must match those registered in the Lemoncert account; no ad-hoc renames.
- Naming collision note: Sync/Synci names collide with existing apps; this no longer matters for distribution.
- SDK retarget to iOS 27 is optional/low priority; re-run Tier C on every OS update regardless.
- The "April SDK deadline" is dropped from the runway.
