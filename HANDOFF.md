# Handoff — probe-monday cleanup

## Proven

- **Relay parity:** Node `server/server.js` and Android `RelayServer.kt` implement the lenient `/mqtt` token rule: absent token is accepted and counted in `mqttUnauthed`; present-but-wrong token closes `4001`; close decrements the counter; `/health` exposes `mqttUnauthed`. Proven by `verify.sh` gate `mqtt tokenless backward compatible`, Node relay suite, and A4 mock-agent run (`mock_exit=0`, `protocolViolations: []`, health `mqttUnauthed:0`).
- **Dashboard playback:** AudioContext is created in the tap handler, every PCM frame retries resume while state is not running, `statechange` interrupted/suspended is retried rather than latched, and `audioBlocked` clears on first scheduled buffer. Proven by `dashboard pcm retry` and dashboard test `PCM retries resume after rejection, handles statechange, and clears audioBlocked on scheduled buffer`. **This is stub-verified only**, not played on an unlocked Android device.
- **Location render fix:** Undefined `refreshNoteData` call removed from `handleLoc`; a valid `loc` frame updates `#where` text and does not throw. Proven by `dashboard loc cleanup` and test `loc frame updates where text without throwing`; negative check failed with `ReferenceError [Error]: refreshNoteData is not defined`.
- **Force-refresh control:** Dashboard `Refresh` button sends `cmd: dump`, shows `refreshing…`, then frame count in 5 s. iPhone `cmd == "dump"` emits current location, keylog backlog path, queued clips, fresh photo, and diagnostics; old clients ignore unknown command. Proven by `force refresh dump`, `mock agent responds to cmd dump with loc, keys, and clip within 5 s`, and A4.
- **Audio session lifetime:** Session activates at boot and deactivates only at teardown; disarm release/5 s delayed reassert removed; mic stop does not deactivate; keepalive unconditional at launch with setting retained as kill switch; `.playAndRecord`/`.voiceChat`/`[.mixWithOthers, .allowBluetooth]`; interruption `.ended` + `.shouldResume` and `.oldDeviceUnavailable` reactivate; background location flags set together. Proven by `audio session lifetime` gate and Swift source tests; both negative checks failed the gate then restored green.
- **Call capture:** Connected/ended handling, `callHold` clear on disconnect, and 20 dB far-end gain/limiter before PCM16 encode. Proven by `call capture gain` and Swift tests; Swift compilation is CI-only.
- **Keylog protocol:** Existing relay tests prove `lineIds` round-trip and reload persistence. Live `sync Keys` Full Access round-trip is **unproven**: no connected relay agent or iPhone diagnostic was available (`/health` returned `device:false`, keylog health empty).

## Unproven / blocked

- No iPhone is available in this environment, so the Swift lifetime/call-capture harness was not run locally (`swiftc` absent); CI is the only compiler.
- No working adb connection; pairing attempts failed (protocol fault), so no device logcat, UI prompt confirmation, or live microphone/call/audio verification.
- Android playback was verified with a stubbed AudioContext in Node tests only.
- Keylog Full Access/keystroke test is blocked on live phone access; relay line-id tests pass.
- Force-quit iOS capture cannot be made reliable without APNs/push-triggered execution; this is the hard iOS limit.

## Outstanding debt, in order

1. Flip `/mqtt` from lenient tokenless fallback to strict token enforcement once the updated IPA is installed and confirmed token-bearing.
2. Rotate device/viewer/control tokens with relay counter reset (`configure.sh` semantics) and re-pair.
3. Fix duplicate clip save path/behavior if still observed.
4. Re-check `refreshNoteData` history/render behavior on live data now that the dead call is gone.

## Invariants

- `server/public/index.html` and `status.js` are md5-gated across all three copies; always run `./build.sh` after dashboard edits.
- One `versionCode` bump per deployment; current value is `300`.
- iOS changes batch into one commit/install; do not push iOS alone.
- Failures stay silent: status line or error strip, never a dialog; no new notification, channel, permission, or badge.
- Keep lenient `/mqtt` gate until the older IPA is replaced; strict flip is deferred.
- Never weaken a test or delete a verify gate; retarget with route/function scope.

## Environment notes

- No iPhone attached; no usable adb pairing; `ss` in Termux cannot open netlink (A4 readiness used `/health` curl).
- CI is the only Swift/Kotlin compiler; local JS checks use `node --test`.
- `gh-pages` is the installer artifact channel, not the live dashboard source of truth.

## Verify the tree

```bash
cd /data/data/com.termux/files/home/life360-monitor
node --test tests/*.test.mjs
./verify.sh
./build.sh
md5sum server/public/index.html android/app/src/main/assets/index.html android/app/src/main/assets/public/index.html
md5sum server/public/status.js android/app/src/main/assets/status.js android/app/src/main/assets/public/status.js
grep -n versionCode android/app/build.gradle.kts
git status --short
```

Expected: tests all pass; `ALL GOOD`; `synced 3 copies from server/public`; three identical hashes in each md5 set; `versionCode = 300`; clean status.

## Regression story

- Connection was reported foreground-only: the agent connected while foregrounded and dropped in background with `kAudioSessionNotActiveError`; the prior disarm path deactivated audio and delayed reassert. The new lifetime rule keeps the session active until teardown and handles interruption/route reactivation; this still needs a real iOS install to confirm background behavior.
- On 2026-12-15 the relay `down` counter was observed about 8 days stale; counter persistence/coalescing and restart seeding were part of the relay hardening history, while the live counter still needs monitoring after install.
