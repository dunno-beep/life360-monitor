# Working in this repo

Two-phone monitoring system. iPhone captures, Android relays, WebView dashboard reads.

## Source of truth

- Dashboard source: `server/public/index.html` and `server/public/status.js`.
- `android/app/src/main/assets/index.html`, `assets/public/index.html`, `assets/status.js` are GENERATED copies. Never edit them. `build.sh` syncs them; `verify.sh` md5-compares all three.
- The relay exists twice: `android/.../RelayServer.kt` and `server/server.js`. Same wire contract. Change one, change both.
- Crypto exists in four places: `iphone/Crypto.swift`, `android/.../Crypto.kt`, `android/.../RelayCrypto.kt`, `server/server.js`. Frame layout is `dir(1) || counter(8 BE) || iv(12) || ct || tag(16)`. Do not change layout, info string `l360.v2`, or clip info `l360.clip` without changing all four.

## Crypto rules that are easy to break

- Authenticate BEFORE advancing the replay counter, on success only.
- `last[dir] = max(seen, n)` — never plain assignment, or a stale frame walks the counter backwards.
- Counters are epoch milliseconds and must never regress. The device persists a floor in `ctr` for this.
- Changing the token requires clearing counters (`l360relay` prefs, `server/.relay-state.json`). `configure.sh` does it. Skipping it gives a silent dead uplink.

## Auth model

Three tokens: device, viewer, control. `Bearer` header or `?t=`.

- `/upload`, `/keys`, `/diag` POST: device only.
- `/health`, `/diag` GET, `/geo`, `/clips/*`: any of the three.
- WebSocket: device token = device role, viewer = read-only, control = may command. `canControl` gates viewer frames. Do not weaken it.

## Binary frames

Tagged. First byte `0x00` = PCM, `0x01` = JPEG, untagged reads as PCM. Both `RelayService.pushBin` and dashboard `onmessage` decode the tag. A new binary type means changing both.

## Verification

Never claim done without `bash build.sh && bash verify.sh`.

`verify.sh` is a grep regression suite. If you rename a symbol it greps, update the gate in the same change.

You cannot compile Swift here — no `swiftc` on the device, CI does it. Keep Swift edits small and mechanical. Kotlin also compiles only in CI. JS can be checked: `node --check <file>`.

## Hard limits

- iOS extension principal classes need `@objc(Name)` or they launch blank. Keyboard needs user-granted Full Access for network.
- **App Groups are intentionally NOT used yet.** Current signing is a single wildcard certificate/profile; do not rely on cross-process App Group storage or add new `UserDefaults(suiteName:)` dependencies. Extensions keep their own defaults and post over HTTP. A future App Group phase will require explicit app + extension provisioning profiles and entitlements; until then `Config.shared` must remain best-effort with a `.standard` fallback.
- **Signed iOS workflow must not skip.** `.github/workflows/ios-signed.yml` builds unsigned and manually codesigns the app and both appex targets with the single wildcard profile/identity, then packages and publishes the IPA, manifest, and `version-ios.txt`. Missing or invalid signing secrets fail the run.
- `verify.sh`'s swift parse block only runs where swiftc exists. Do not assume it ran.

## Style

- Smallest change. No refactors, no new dependencies, no speculative files.
- Preserve everything unrelated in a file you touch.
- Commit messages: `area: lowercase summary`.
- Leave `.gitignore` alone.

## Known dead code, do not "fix"

`MainActivity.doUpdateLegacy`, `RelaySupervisor.shellQuote`/`setRepo`/`DEFAULT_DIR`, the old inline `/keys` matcher in `RelayServer.keys()`, the `#repo` bridge methods. `Permissions.check(.keylog)` returns nil by design — the relay reports that health entry.
