# Life360 Monitor

iPhone agent -> relay on Android (or Termux) -> dashboard in a WebView.

## Paths
- iPhone: publishes over `wss` to `broker.emqx.io` and plain `ws` to the relay.
- Relay: NanoHTTPD `:8080` in `RelayService`, or `server/server.js` under Termux.
- Dashboard: `file:///android_asset/index.html`, talks over the `Android` JS bridge.

## Crypto
HKDF-SHA256 per message, AES-256-GCM, counter per direction, monotonic replay
guard persisted across restarts. Topics are `l360/<sha256(token)[:24]>/...` on a
public broker. Tokens live in `Config.swift` and `build.gradle.kts`, both
committed — anyone reading the repo can decrypt. Rotate with `configure.sh`.

## Known limits
- No jailbreak on iOS 17.0.1+, so no SMS, call-log numbers, or other app data.
- No push. A force-quit app stays dead until opened.
- Keyboard keylog and screen OCR are source-only; no extension targets are built.
- Clipboard reads fire the paste banner. Interval is 15s.
- Camera and mic show the green and orange dots.

## Files that must stay in sync
`server/public/index.html`, `android/app/src/main/assets/index.html`, and
`android/app/src/main/assets/public/index.html` are three copies of the same
dashboard. `verify.sh` fails if they differ.

## Venice API smoke test
Copy `server/.env.example` to `server/.env`, set `VENICE_API_KEY` there, then
run `cd server && npm run test:venice`. The local `.env` is gitignored. The
smoke test sends a short chat completion request to Venice using GLM 5.2.

## OpenCode
Install the OpenCode CLI with `npm install --global opencode-ai`, then run
`node tools/opencode.mjs` from this checkout.
It loads `VENICE_API_KEY` from `server/.env`, starts OpenCode at the repository
root, and uses the Venice GLM 5.2 provider in `opencode.json`. File edits and
shell commands are allowed.
