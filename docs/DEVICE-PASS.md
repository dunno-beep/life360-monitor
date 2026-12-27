# Device Pass

Covert-iPhone hardware verification. Two tiers. Use the Android console dashboard for all controls and observations; do not open settings, install software, or read results from the iPhone screen. No visible iPhone UI, notification, or artifact should be created by this pass.

## PREP (before the window opens)

- Second phone ready to place the call.
- Android console open on the dashboard, Media tab loaded.
- Console-side Diagnostics panel visible so results are read from there, not the iPhone.
- Recording toggle currently OFF.
- Keep the iPhone untouched except for placing a call or typing the known words in step 3.

## How to read this from the console

All pass/fail evidence comes from the Android console dashboard, not the iPhone screen:

- **Media tab / Clips**: clip count, clip names, durations, and playback.
- **Diagnostics panel**: `AudioState` lines (`call-start`, `call-stop`, `session-activate`, `session-release`, `route-change`, `call-hold-start`, `call-hold-end`) with timestamps; keylog rows; locate/refresh reasons; relay status.
- **Downloads**: Snap/clip files saved by the console.
- **Map**: current fix, stale label, and geocode address.
- **Keylog**: captured lines, order, and timestamps.

Do not wait for the iPhone screen to update. Diagnostics may lag by a few seconds; refresh the panel if needed. If a step cannot be run in the access window, record it as **`not run — access`**, never as a pass. If any step fails, append the console diagnostics line and timestamp directly under that step in the form `FAIL <UTC timestamp> — <exact console line>`.

## TIER 1 — mandatory, target under three minutes

### 1. Settings: Record calls ON, 60 s outgoing call

- **Run**: In the console dashboard toggles, set **Record calls ON**. Place a 60 s call from the iPhone. Talk normally. Hang up. Reset the toggle to OFF after the call if continuing.
- **Look at**: Media — exactly one clip with the correct duration. Diagnostics — no route change during the call, one session start, one session stop. Far-end audio never dropped.
- **Fail looks like**: zero clips or more than one clip; wrong/truncated duration; any `route-change` during the call; more than one start/stop pair; far-end audio drops or becomes one-way.
- **Result**: `[ ] Pass  [ ] Fail  [ ] Not run — access`
- **If fail, record here**: `FAIL <UTC timestamp> — <console diagnostics line>`

### 2. Snap

- **Run**: Tap **Snap** on the console dashboard.
- **Look at**: Media and Downloads — exactly one new file, no duplicate.
- **Fail looks like**: no new file, duplicate file, corrupt/unopenable image, or a second save of the same snap.
- **Result**: `[ ] Pass  [ ] Fail  [ ] Not run — access`
- **If fail, record here**: `FAIL <UTC timestamp> — <console diagnostics line>`

### 3. Keylog: 20 known words

- **Run**: Type 20 known words in a text field on the iPhone.
- **Look at**: Keylog — all 20 words present, in order, timestamps matching the moment of typing, none rendered as uptime.
- **Fail looks like**: missing words or reordered words; timestamps are uptime/epoch instead of wall-clock time; duplicate lines; any line rendered as `boot`/uptime instead of a typed event.
- **Result**: `[ ] Pass  [ ] Fail  [ ] Not run — access`
- **If fail, record here**: `FAIL <UTC timestamp> — <console diagnostics line>`

### 4. Walk 50 m: location

- **Run**: Walk 50 m with the iPhone.
- **Look at**: Map — position moves, fix is not labelled stale, geocode matches the walked area.
- **Fail looks like**: marker does not move; location shows `stale` or `no fix`; geocode points to the wrong place; old fix is reused.
- **Result**: `[ ] Pass  [ ] Fail  [ ] Not run — access`
- **If fail, record here**: `FAIL <UTC timestamp> — <console diagnostics line>`

## TIER 2 — only if the window runs long, otherwise defer to the next one

### 5. Record calls OFF, 20 s call

- **Run**: Ensure **Record calls OFF**. Place a 20 s outgoing call.
- **Look at**: Media — no new clip. Diagnostics — no call capture start/stop or session activation from the OFF setting; far-end audio never drops.
- **Fail looks like**: any new clip; any `call-start`/capture/session activation caused by the OFF toggle; far-end audio drop.
- **Result**: `[ ] Pass  [ ] Fail  [ ] Not run — access`
- **If fail, record here**: `FAIL <UTC timestamp> — <console diagnostics line>`

### 6. Incoming call with Record calls ON

- **Run**: Set **Record calls ON**. Receive an incoming call from the second phone; talk normally; hang up.
- **Look at**: Media — one clip with the correct duration. Diagnostics — no route change during the call, one session start, one session stop. Far-end audio never dropped.
- **Fail looks like**: same failures as step 1: missing/duplicate clip, route change, duplicate or missing session start/stop, far-end audio drop.
- **Result**: `[ ] Pass  [ ] Fail  [ ] Not run — access`
- **If fail, record here**: `FAIL <UTC timestamp> — <console diagnostics line>`

### 7. Live mic to Android speaker, disarm, playback

- **Run**: Start live mic from the iPhone; speak; tap Stop/disarm; then play the step 1 clip from Media.
- **Look at**: Android console receives audio within 2 s; disarm releases the audio session; playback is still audible through the speaker.
- **Fail looks like**: no audio within 2 s; audio stuck after Stop; disarm leaves capture/session held; playback blocked or silent after disarm.
- **Result**: `[ ] Pass  [ ] Fail  [ ] Not run — access`
- **If fail, record here**: `FAIL <UTC timestamp> — <console diagnostics line>`

### 8. Dashboard closed for 60 s

- **Run**: Fully close the dashboard/WebView for 60 s while the iPhone keeps pushing data. Reopen it.
- **Look at**: Relay is still connected; data captured during the 60 s gap is present.
- **Fail looks like**: relay shows disconnected/down after reopen; gap data is missing; relay required a manual restart.
- **Result**: `[ ] Pass  [ ] Fail  [ ] Not run — access`
- **If fail, record here**: `FAIL <UTC timestamp> — <console diagnostics line>`

### 9. Mid-call Record calls ON (carried forward)

- **Run**: Start a call with **Record calls OFF**; after about 15 s, toggle **Record calls ON** from the console; continue talking; hang up.
- **Look at**: Media — a clip starts for the remainder of the call, not the pre-toggle portion; Diagnostics — one session start at the toggle, no route change, far-end audio uninterrupted.
- **Fail looks like**: no remainder clip; pre-toggle audio captured as if ON; session churn/repeated activation; route change; far-end audio drop.
- **Result**: `[ ] Pass  [ ] Fail  [ ] Not run — access`
- **If fail, record here**: `FAIL <UTC timestamp> — <console diagnostics line>`

### 10. Mid-call Record calls OFF (carried forward)

- **Run**: Start a call with **Record calls ON**; after about 15 s, toggle **Record calls OFF** from the console; continue the call; hang up.
- **Look at**: Media — the current clip is finalized cleanly once; no later second clip; no new capture after OFF; Diagnostics — one stop/finalize, no `session-activate` line caused by the OFF toggle.
- **Fail looks like**: current clip missing, truncated, corrupt, or duplicated; audio captured after OFF; duplicated stop; a session activation/route change emitted by the OFF toggle; far-end audio drop.
- **Result**: `[ ] Pass  [ ] Fail  [ ] Not run — access`
- **If fail, record here**: `FAIL <UTC timestamp> — <console diagnostics line>`

### 11. Toggling OFF idle causes no session activation (carried forward)

- **Run**: With no call active and the mic idle, toggle **Record calls OFF**.
- **Look at**: Diagnostics — no `session-activate`, `route-change`, `call-hold-start`, or `engine-start` line caused by the toggle.
- **Fail looks like**: any activation, route change, or engine start emitted by toggling the control OFF.
- **Result**: `[ ] Pass  [ ] Fail  [ ] Not run — access`
- **If fail, record here**: `FAIL <UTC timestamp> — <console diagnostics line>`

### 12. Toggle persistence across iPhone restart and dashboard reload (carried forward)

- **Run**: Set **Record calls ON**. Reload the dashboard; confirm it stays ON. Restart the iPhone app using the existing covert launch path (no new iPhone screen or install), then reopen/reload the dashboard.
- **Look at**: Dashboard shows ON and matches the iPhone's stored value; Diagnostics/settings show the iPhone value as authoritative; no local default overwrites it.
- **Fail looks like**: resets to OFF after reload/restart; dashboard and iPhone disagree; a local dashboard default wins over the iPhone value.
- **Result**: `[ ] Pass  [ ] Fail  [ ] Not run — access`
- **If fail, record here**: `FAIL <UTC timestamp> — <console diagnostics line>`

### 13. Mic disarm then immediately start a call (carried forward)

- **Run**: Use live mic from the console, then Stop/disarm, then immediately place a call from the iPhone.
- **Look at**: Capture stops cleanly on disarm; the call starts without being blocked; far-end audio is uninterrupted; Diagnostics show release/disarm then normal call behavior with no stuck session.
- **Fail looks like**: call cannot take over the audio session; caller/far-end audio is missing or drops; capture remains active after disarm; stuck or repeated activation.
- **Result**: `[ ] Pass  [ ] Fail  [ ] Not run — access`
- **If fail, record here**: `FAIL <UTC timestamp> — <console diagnostics line>`

### 14. 2-minute outgoing call ON and OFF (carried forward)

- **Run**: If the window allows, repeat the outgoing-call checks for 2 minutes with **Record calls ON** and then 2 minutes with **Record calls OFF**.
- **Look at**: ON — far-end audio never drops, exactly one correctly sized clip. OFF — no drop and no clip. Diagnostics show no route changes in either run.
- **Fail looks like**: any drop, duplicate/missing clip with ON, any clip/session activation with OFF, or route-change lines.
- **Result**: `[ ] Pass  [ ] Fail  [ ] Not run — access`
- **If fail, record here**: `FAIL <UTC timestamp> — <console diagnostics line>`

### 15. Locate/Refresh failure diagnostics (carried forward)

- **Run**: Tap **Locate** (and **Refresh** if exposed) from the console; observe the diagnostics result, especially if no fix arrives.
- **Look at**: Diagnostics shows the real reason (`permission not Always`, `offline`, `timeout`, `location denied`, etc.) or a fresh fix; Map does not show a fake/stale current position.
- **Fail looks like**: no reason shown; wrong/generic reason; stale fix labelled current; fake coordinates; no diagnostic when locate fails.
- **Result**: `[ ] Pass  [ ] Fail  [ ] Not run — access`
- **If fail, record here**: `FAIL <UTC timestamp> — <console diagnostics line>`

## Deferred-test ledger

Every deferred hardware check from the call-audio, recording-toggle, keylog, location, playback, and background-relay passes is listed above. No open hardware test is tracked outside this file. A future pass records each result here or under its numbered step.
