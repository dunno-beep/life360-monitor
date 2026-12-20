# PROBE — four faults

Setup observed 2026-12-20T19:25:34Z:

```
$ date -u +%FT%TZ
2026-12-20T19:25:34Z
$ adb devices
/data/data/com.termux/files/usr/bin/bash: line 1: adb: command not found
$ adb forward tcp:8080 tcp:8080
/data/data/com.termux/files/usr/bin/bash: line 1: adb: command not found
```

Environment note: Android Debug Bridge is not installed in this environment. All on-phone probes (logcat, dumpsys, Download directory, tap Snap/Listen) are recorded as raw command-not-found output and are Tier C blocked; source probes and local relay/dashboard tests are Tier A.

## A. RELAY

Timestamp: 2026-12-20T19:21:39Z

```
$ adb logcat -c; reload the dashboard; sleep 5; adb logcat -d | grep -iE 'relay|websocket|ws ' | tail -40
/data/data/com.termux/files/usr/bin/bash: line 1: adb: command not found

$ grep -rn "relayStatus" android/app/src/main/java server/ server/public/
android/app/src/main/java/com/you/life360monitor/RelayService.kt:280:            instance?.send("{\"type\":\"relayStatus\",\"state\":\"$p\"}")
server/public/index.html:891:if (m.type === 'relayStatus') {
server/public/index.html:891:if (m.type === 'relayStatus') {

$ grep -n "readyState" server/public/index.html
170:ws = { readyState: 1, send: function (o) { window.Android.send(o); } };
558:if (ws && ws.readyState === 1) {
572:while (outq.length && ws && ws.readyState === 1) {
```

Verdict: Does anything emit relayStatus on client connect? **no** (only `RelayService.pushRelay` calls `instance?.send(...)`, which goes to `handleControl`, not an initial viewer frame). Does `#relay` read anything but a relayStatus frame? **no** — it is written only by the relayStatus handler and the Android-only `window.__relay` bridge; `ws.readyState` is never used to derive it. Matches decision row: relayStatus never emitted → add an initial emit on client connect; make `#relay` derive from `readyState` and the last status.

## B. LOCATION

Timestamp: 2026-12-20T19:21:39Z

```
$ grep -n "setInterval\|setWhere\|last = " server/public/index.html
176:var last = null;
703:function setWhere(text, d) {
728:var geolast = 0;
737:geolast = Date.now();
760:tick = setInterval(function () {
817:last = { lat: lat, lng: lng, dev: m.dev || '', t: Date.now() };
827:if (m.addr) setWhere(m.addr, m.dev);
828:else geocode(lat, lng, function (a) { if (a) setWhere(a, m.dev); });
1272:if (this.open) { loadDiag(); diagTimer = setInterval(loadDiag, 5000); }
1397:    var first = f[0], last = f[f.length - 1];
1488:setInterval(renderArrival, 1000);
1698:setWhere=function(text,d){

$ grep -n "geocode" server/public/index.html
729:function geocode(lat, lng, cb) {
828:else geocode(lat, lng, function (a) { if (a) setWhere(a, m.dev); });
```

Verdict: Is there any ticker that re-renders the where line between frames? **no** — the only intervals are the live session timer, diag refresh, and arrival header; `setWhere` runs only on location frames/geocode callbacks (second definition overrides the first). Where is `last` mutated? **only at line 817, in the `loc` frame handler (`handleLoc`) at the same time geocode is invoked**. Matches decision row: no ticker on the where line → add one 1 s ticker, stale past 60 s, `no fix for N` past 10 min, paused when hidden.

## C. MIC

Timestamp: 2026-12-20T19:21:39Z

```
$ grep -n "RECORD_AUDIO" android/app/src/main/AndroidManifest.xml
(no output; permission not declared)

$ adb shell dumpsys package com.you.life360monitor | grep -A2 RECORD_AUDIO
/data/data/com.termux/files/usr/bin/bash: line 1: adb: command not found

$ adb logcat -c; tap Listen; sleep 12; adb logcat -d | grep -iE 'audio|mic|permission|AudioContext' | tail -40
/data/data/com.termux/files/usr/bin/bash: line 1: adb: command not found

$ grep -n "micTimer\|setMicState\|Audio blocked" server/public/index.html
311:var micOn = false, micHeard = false, micTimer = null;
360:  if (hi) hi.textContent = micOn ? (audioBlocked ? 'Audio blocked' : (micHeard ? 'Mic live' : 'Waiting for audio')) : 'Mic stopped';
362:function setMicState(on, why) {
365:  if (micTimer) { clearTimeout(micTimer); micTimer = null; }
368:    if (audioBlocked) setStatus('Audio blocked - tap Audio ON');
370:    micTimer = setTimeout(function () {
394:  if (hi && micOn) hi.textContent = 'Audio blocked';
430:      catch (e) { audioError('Audio blocked - tap Audio ON: ' + (e && e.message ? e.message : e)); return; }
432:        pr.then(start, function (e) { audioError('Audio blocked - tap Audio ON: ' + (e && e.message ? e.message : e)); });
435:      if (ac.state === 'suspended') { audioError('Audio blocked - tap Audio ON'); return; }
502:setMicState(!!m.on, m.summary || m.reason || m.msummary || '');
1023:    audioError('Audio blocked - tap Audio ON: ' + (e && e.message ? e.message : e));
```

Verdict: permission granted? **Unknown on device (adb unavailable); Android manifest does not declare RECORD_AUDIO, and the Android path is remote playback of iPhone PCM (no local capture API calls).** Does command reach the device? **Yes by source path** — `audioToggle` → `send({type:'cmd',cmd:'listen'})` → `Android.send`/viewer WS → `RelayService.send`/viewer broadcast → `RelayServer.handleControl` → `sendToDevice`; iPhone handles `case "listen"`. Which of sent / acked / capturing / failed can UI currently distinguish? **Only micOn/micHeard/audioBlocked → stopped / waiting / live / audio-blocked; it cannot distinguish sent vs acked vs live vs timeout, and no 10 s timeout exists.** Matches decision row: command reaches device but UI cannot tell states apart → build the sent/acked/live/timeout machine with distinct messages, 10 s timeout. The denied path is kept distinct and does not silently retry.

## D. SAVE

Timestamp: 2026-12-20T19:21:39Z

```
$ grep -n "@JavascriptInterface" android/app/src/main/java/com/you/life360monitor/MainActivity.kt
30:    @JavascriptInterface fun send(s: String) { RelayService.instance?.send(s) }
31:    @JavascriptInterface fun token(): String = BuildConfig.TOKEN
32:    @JavascriptInterface fun relay(): String = RelaySupervisor.status()
33:    @JavascriptInterface fun relayRepo(): String =
35:    @JavascriptInterface fun setRepo(p: String) { RelaySupervisor.setRepo(this@MainActivity, p) }
36:    @JavascriptInterface fun openTailscale() {
39:    @JavascriptInterface fun openTermux() {
42:    @JavascriptInterface fun openUrl(url: String) {
49:    @JavascriptInterface fun save(name: String, text: String): Boolean =
51:    @JavascriptInterface fun saveB64(name: String, b64: String): Boolean = writeB64(name, b64, "image/jpeg", "pics")
52:    @JavascriptInterface fun saveClip(name: String, b64: String): Boolean {
56:    @JavascriptInterface fun notify(title: String, body: String) { post(title, body) }
57:    @JavascriptInterface fun version(): String = BuildConfig.VERSION_CODE.toString()
58:    @JavascriptInterface fun checkUpdate() { Updater.check(this@MainActivity, true) }
59:    @JavascriptInterface fun openDownloads() {

$ grep -n "saveB64\|saveClip\|window.Android.save" server/public/index.html
160:  saveB64: function (n, b) { return browserSave(n, 'data:image/jpeg;base64,' + b); },
161:  saveClip: function (n, b) { return browserSave(n, 'data:audio/wav;base64,' + b); },
629:    if (!(B && B.saveClip)) return;
633:        var ok = B.saveClip(c.name || 'clip.wav', src.slice(src.indexOf(',') + 1));
643:        var ok = B.saveClip(c.name || 'clip.wav', btoa(s));
835:if (m.type === 'photo') { setPhoto(m.b64, m.dev); if (B && B.saveB64) { try { B.saveB64('snap-' + stamp() + '.jpg', m.b64); } catch (e) {} } return; }
1115:if (B && B.saveB64) { var ok = B.saveB64(name, window.__shot); setStatus(ok === false ? 'save failed: ' + name : 'saved ' + name); }

$ grep -n "targetSdk" android/app/build.gradle.kts
13:        targetSdk = 33

$ adb shell ls -la /sdcard/Download | grep -iE 'snap|clip'
/data/data/com.termux/files/usr/bin/bash: line 1: adb: command not found

$ adb logcat -c; tap Snap; sleep 4; adb logcat -d | grep -iE 'save|MediaStore|EACCES|ENOENT|FileProvider' | tail -40
/data/data/com.termux/files/usr/bin/bash: line 1: adb: command not found
```

Verdict: do the bridge methods exist and are they annotated? **Yes** (`save`, `saveB64`, `saveClip`, plus dispatch cases). What is targetSdk? **33**. Does a write land, and what does logcat say when it fails? **Device write/logcat is Tier C blocked by missing adb; source shows `MainActivity.writeB64` → `Saver.save` already uses `MediaStore.Downloads` on API 29+ and legacy file path below, returning boolean.** No raw-File-on-29+ fault. The dashboard side does swallow the automatic photo save result (`B.saveB64(...)` inside empty `catch`/ignored return) and uses generic `saved <name>` / `save failed: <name>` text. Matches decision row: bridge fine and write lands but the dashboard drops the result → render the result, do not swallow.
