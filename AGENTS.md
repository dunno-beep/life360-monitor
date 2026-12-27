# sync 2.0 / synci 2.0 — rewrite contract

This repository is a clean-room rewrite: iOS app **sync 2.0** and Android app
**synci 2.0**. Every file under `ios/`, `android/`, `dashboard/`, `scripts/`,
`tests/`, `tools/`, `.github/` and this file is new. Do not copy or port old
source. Old commits are reference only.

## Fixed facts (do not drift)

- iOS target: iPhone 13, iOS 26.6, no jailbreak, no TrollStore, signed/sideloaded only.
  CI conflict: the available `macos-15` runner ships Xcode 26.3 (no iOS 26.6 SDK)
  and `macos-26` queued/cancelled, so the build minimum is 26.0; the app runs on
  iOS 26.6. Report this conflict; do not silently claim a 26.6 SDK build.
- iOS bundle id: `app.cassava9339.ivory1607` (EXACT, never a wildcard).
- Keyboard appex bundle id: `app.cassava9339.ivory1607.keyboard` (target `Life360Keyboard`).
- Team: `LJ2439J8P7`.
- Provisioning profile: `LJ2439J8P7.app.cassava9339.ivory1607`.
- Provisioned UDID: `00008110-0004058C1410E01E`.
- Profile expiry: **2027-10-31**.
- App Group asserted in both the app and keyboard profiles and written by the app:
  `group.f0f60c3925d8a7e3.1`.
- Keyboard provisioning profile secret: `SIGN_PROVISION_KEYBOARD_B64` (one
  standardized name; no alias). Both profiles must carry the
  device UDID and app group `.1`, and the keyboard profile must carry
  `LJ2439J8P7.app.cassava9339.ivory1607.keyboard`.
- BG refresh identifier: `com.cassava.l360.refresh` (matching project.yml and
  `BGTaskScheduler` register call).
- Preserved features (must be tested/proven): location, battery, motion,
  clipboard (60 s poll interval), app-group writes, seal/ack/replay-guard crypto,
  pairing + QR, outbox, and the three-identical-dashboard rule (source + two
  Android asset copies).
- No paid Apple account. Anything needing a paid entitlement degrades with an
  `alert` and never crashes.
- iOS CFBundleDisplayName and CFBundleName: `sync 2.0`.
- Android label: `synci 2.0`; notification channel id `synci`; foreground
  notification title `synci 2.0`.
- CI gate: unit tests (`node --test`), Swift tests, Android JVM tests, `bash verify.sh`,
  green Xcode build, green Gradle build. Never block a milestone on a human or a phone.

## Repository map

- `ios/` — XcodeGen project (`ios/project.yml`), app `Sync2`, keyboard appex
  `Life360Keyboard`, and `ios/Tests/` Swift test sources compiled on macOS CI.
- `android/` — dependency-light Java Android app `synci 2.0` with embedded
  foreground relay and WebView dashboard; JVM unit tests under
  `android/app/src/test/`.
- `dashboard/index.html` — the only dashboard source. `scripts/build-dashboard.sh`
  emits `android/app/src/main/assets/index.html` and
  `android/app/src/main/assets/public/index.html`.
- `tools/mock-relay.mjs` — stdlib-only Node mock relay (HTTP + WebSocket + minimal
  MQTT-over-WebSocket) used by transport/diag tests and local development.
- `tests/` — Node tests (`node --test tests/*.test.mjs`) for wire crypto, mock relay,
  and dashboard source/copies.
- `.github/workflows/ios.yml` — unsigned build, identity import, app + keyboard
  profile asserts, **sign `Life360Keyboard.appex` with its own profile and own
  entitlements first, then sign `.app` with its own profile/entitlements**, assert
  exactly one named signed appex, deep verify, package, and publish.
- `.github/workflows/android.yml` — verify, Node tests, Gradle JVM tests, APK build.

## Signing pipeline (ios.yml)

- Secrets used: `SIGN_P12_B64`, `SIGN_P12_PASS`, `SIGN_PROVISION_B64`,
  `SIGN_PROVISION_KEYBOARD_B64`, `DEVICE_UDID`.
- Assert before signing both profiles: decoded valid; Team `LJ2439J8P7`; app
  profile `application-identifier` = `LJ2439J8P7.app.cassava9339.ivory1607`;
  keyboard profile application identifier =
  `LJ2439J8P7.app.cassava9339.ivory1607.keyboard`; each `ProvisionedDevices`
  contains `00008110-0004058C1410E01E`; each has
  `com.apple.security.application-groups` containing `group.f0f60c3925d8a7e3.1`;
  both not expired; fail loudly on any miss.
- Sign inner-to-outer: copy keyboard profile to the exactly-one
  `Life360Keyboard.appex/embedded.mobileprovision`, remove old appex signature,
  `codesign --force --sign "$ID" --timestamp=none --entitlements <keyboard ent>`
  the appex, embed app profile in `.app`, `codesign` app with app entitlements.
  Assert exactly one appex, named `Life360Keyboard.appex`, with both
  `_CodeSignature` and `embedded.mobileprovision`; verify appex, app, then
  `--deep --strict` the app. Package `sync2-signed.ipa` + `manifest.plist` and
  publish to `latest` with `--clobber`.
- Keyboard must be added in Settings → General → Keyboard → Keyboards →
  **sync Keys** → **Allow Full Access**; the extension must survive reboot/re-sign
  and every reinstall repeats this step (device-only proof reported honestly).

## Wire protocol — whole data set, nothing else

Device → relay types and fields:

- `loc`: `lat`, `lon`, `acc`, `speed`, `heading`, `t`
- `key`: `lines`, `lineIds`, `ats`, `sessions`
- `call`: `direction`, `state` (`start`/`end`), `seconds`
- `pcm`: live downsampled audio, `b64` (and `on`, `engine` state)
- `photo`: JPEG `b64` (legacy small path; new media uses chunked `media`)
- `photoLoc`: `lat`, `lon`, `t`
- `battery`: `level`, `charging`
- `power`: `lowPower`, `thermal`, `level`, `charging`
- `motion`: `activity`
- `clipboard`: `text` (restored/preserved)
- `clip` / `photo`: blob media via chunked `media` envelopes (whole blob sealed once)
- `clip` legacy `POST /upload` retained for compatibility
- `media`: chunked media envelope `{action: chunk|sync, blobId, seq, total, sha256,
  chunkSha256, kind, name, seconds, bytes, b64}`
- `alert`: `title`, `reason`, `feature`, `ok`, `at`
- `boot`: `uptime`, `rebooted`
- `diag`: `line`

Relay → device:

- `cmd`: `listen` (optional `seconds`), `stopListen`, `snap`, `front`, `locate`,
  `hist`, `state`, `recheck`
- `ack`: `id`
- `mediaAck`: `{blobId, seq|sync, ok, reason?, have[], complete?, duplicate?}`

Every non-media device message has an `id`. Supporting internals only: geofence
arm/disarm, schedule window, keyword matching server-side on `key` lines,
store-and-forward, replay windows, pairing URI/QR. Mic wire state is carried in
`diag` lines (`mic on=<0|1> engine=<0|1> state=<state>`) so the relay/dashboard
can display `on` (listening) and `engine` independently without adding a wire
type.

Restored/preserved: clipboard, pairing + QR, app-group writes. Dropped: wifi,
net/disk, installed apps, contacts, calendar, reminders, health, screen time.
Screen OCR is gated: implement only after chunked-media acceptance tests pass.

## Crypto (both projects, exact)

- Key: HKDF-SHA256, IKM = UTF-8 device token, salt = `sync2`, info = `wire`,
  32-byte output.
- Messages: AES-256-GCM, 96-bit nonce = 64-bit big-endian
  `(direction << 63) | counter` + 32-bit zero. `direction` 0 = up/device→relay,
  1 = down/relay→device. Separate persisted monotonic counters per direction.
- Reject any incoming nonce whose counter is at or below that direction's
  high-water mark; authenticate before advancing the high-water mark. Keep a
  64-entry FIFO seen-id set and reject duplicate `id` values (store-and-forward
  replay protection).
- Frame bytes: `nonce(12) || AES-GCM combined(ciphertext || tag 16)`. Plaintext is
  UTF-8 JSON.
- Clip upload: magic `S2CL` (4 bytes) + random 12-byte nonce + AES-GCM combined
  ciphertext+tag under the same derived key. Relay rejects wrong magic or GCM tag.
- Chunked media: whole blob sealed once (AES-GCM, direction 0 nonce counter advances
  once per blob on a dedicated media counter domain); ciphertext split into
  `<=256 KiB` chunks, each carries `blobId/seq/total/sha256` (whole sealed blob)
  plus `chunkSha256`. Per-chunk `mediaAck`; only failed chunks retry, max 5,
  exponential backoff; corrupted/duplicate/out-of-order chunks handled; relay
  verifies whole-blob SHA-256 before decrypt/storage; persisted manifest enables
  resume after app kill/relay restart; source file deleted only after final
  chunk ack confirms completion. Raised ingest ceiling 64 MiB; oversize increments
  and logs `ingest oversize` counters (never silent drop). Capture caps: JPEG
  1600px longest edge and <=200 KB; WAV 16 kHz mono <=60 s.

## Transport / outbox rules

- `Transport` protocol has `isUp`, `send(Data)`, `onReceive`. Implementations:
  WebSocket (`/ws`, bearer token) and MQTT 3.1.1 over WebSocket (`/mqtt`).
- One facade selects exactly one transport: prefer WebSocket; when it fails or is
  not up, disconnect it and fall back to MQTT. Never run both at once.
- WebSocket target: tailnet address when `Tailnet.up`, else LAN address.
- Ping every 30s; reconnect backoff 3s → 60s capped; bounded attempts
  (`ReconnectPolicy.maxAttempts = 8`), no unbounded retries and no unbounded timers.
- Outbox: disk JSONL at Documents/outbox.jsonl, 2 MB cap (evict oldest),
  one in-flight message, 10s ack timeout, 3s retry; on transport change cancel
  the in-flight attempt and re-send on the new transport.

## Mic / camera / refresh / settings rules

- Mic states: `idle → arming → live → stopping → idle`; one owner/queue.
  `on` means listening; `engine` is separate. Default mode `onDemand`.
  `stopListening` always ends with `on:false`. Session activation retried 3× at
  300ms spacing; every failure logged with reason and surfaced as an `alert`
  with feature `mic`.
- Camera: serialised worker/queue, one operation at a time, 6s hard timeout,
  lazy session start and stop when no live stream active; every failure emits
  an `alert` with reason and feature `camera`.
- BG refresh: register before any other init work; expiry handler completes
  exactly once; 20s bounded work; latched completion.
- Settings: one `FeatureKey` enum, one store, one exhaustive `apply()` switch.
  Permissions are re-requested whenever status is `notDetermined` (not only at
  first launch). A denied prompt can be retried from hidden settings.
- Covert iOS acceptance: black launch UI, hidden status bar, no icons/splash
  text, `showsBackgroundLocationIndicator = false`, silent zero-volume
  keepalive only when mic engine is not running, app-switcher card blanked,
  badge cleared on background, settings only via 5 taps in a 100×100 invisible
  top-left target within 3s, no iOS notifications/sounds/banners, no `print`;
  diag lines go to the relay ring buffer only.

## Relay and dashboard

- Routes: `/upload`, `/keys`, `/geo`, `/diag`, `/health`, `/clips/*`, Asset
  fallback; plus transport endpoints `/ws` and `/mqtt`.
- Every mutating route bearer-gated; `/diag` GET tolerates a missing token;
  `Access-Control-Allow-Origin: *` on success and error responses.
- Ring buffers capped; keyword matching server-side on key lines; clip magic and
  tag validated before storing.
- Dashboard: single source `dashboard/index.html`; build step emits both Android
  asset copies; `verify.sh` md5-compares source and both copies. Tabs, IndexedDB
  persistence, alert detail overlay, doctor, mic display with separate `on` and
  `engine` booleans.

## Defect register — do not reproduce

1. `disarmNow` sending `mic on: keep` where `keep = shouldRun` — v2 uses `on`
   strictly for listening; stopping always sends `on:false`, engine separately.
2. Signing the appex with the main app profile/entitlements — normally CI signs
   the exactly-one `Life360Keyboard.appex` with its own keyboard profile/entitlements
   before signing the app. **Temporary known-decaying exception:** while
   `SIGN_PROVISION_KEYBOARD_B64` is empty, CI signs the appex with the app profile
   and app entitlements and logs `appex signed with app profile - known-decaying`;
   README.md records the decay and the keyboard-profile-only fix.
3. Verifying deep while appex is unsigned/inconsistent — no longer applicable:
   appex is signed first with its own profile, then app, then both strict and
   `--deep --strict` verification must pass. Invert assertion to require exactly
   one named signed appex.
4. Keylog health judged by app-group counters — v2 keylog health is computed by
   the relay from received `/keys` and diag; app-group writes are preserved for
   shared state but are not the keylog health source.
5. Relay watchdog probing `127.0.0.1` on iOS — watchdog targets the configured
   relay endpoint (tailnet/LAN), never loopback.
6. Permissions requested only in first-run onboarding — every service calls
   `requestIfNeeded` whenever status is `notDetermined`; hidden settings has a
   re-request action.

## Dependencies (named, minimal)

- Build-only: XcodeGen (brew on CI), Android Gradle Plugin 8.2.2 with Gradle 8.5,
  Java 17.
- Android JVM tests: JUnit 4.13.2 and `org.json:json:20240303` (test classpath only;
  Android runtime uses platform `org.json`).
- No runtime third-party libraries in either app; Node tools use standard library only.

## Tests and review protocol

- Local/CI gates: `node --test tests/*.test.mjs`, Swift tests (macOS CI),
  `cd android && gradle testDebugUnitTest`, and `bash verify.sh`.
- Before every milestone commit: re-read every touched file; walk the defect
  register top to bottom; run all gates; report item/pass/fail/evidence; re-read
  the diff and remove caller-dependent assumptions; only then commit.
- No feature is done until tests and `verify.sh` cover it. Every commit keeps CI green.
- Retract a wrong hypothesis in one line; do not quietly re-architect.

## Milestones

1. Skeleton: signing green, exactly one named signed appex, transport connects, Diag posts.
2. Location, geofence, schedule window; preserved clipboard/app-group/pairing-QR proof.
3. Camera snap/flip/live + JPEG caps.
4. Mic listen/stop, PCM, clip capture, WAV 60s cap, keepalive interaction.
5. Dashboard against new protocol (three identical copies).
6. Battery, power, motion, photoLoc, photos, call log.
7. Hardening: low-power backoff, store-and-forward under transport loss, chunked
   media acceptance (lost/corrupt/dup/out-of-order/resume/relay restart/5 MB).
8. Keyboard appex wired end to end, signed own profile/entitlements, reboot/re-sign/48h
   device acceptance (CI proves signing/runtime wiring; physical survival is device-only).
