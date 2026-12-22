# Transport and relay hardening report

## Step A — sealed binary test fixtures and device binary validation (DONE)

Files touched:
- `android/app/src/main/java/com/you/life360monitor/RelayServer.kt`
- `server/server.js`
- `tests/relay.test.mjs`
- `verify.sh`

Gate added:
- `binary ws validates device frames`

Behavior:
- Android device WebSocket binary branch validates via `Crypto.openBinary(...)` before `pushBin` and `broadcastBinary`.
- Node device WebSocket binary branch validates via `decBin(data)` before broadcasting.
- Test fixture adds `sealBinary(dir, n, bytes)` using the existing `derive()`/AES-GCM/9-byte counter-envelope scheme, seals JPEG, PCM, and superseded JPEG with direction `2` and incrementing counter, and keeps the broadcast, supersede, and decrypted payload assertions.
- PCM fixture carries a valid even-length 16-bit PCM sample (one zero pad byte added to the stale odd-length fixture).
- Negative test: reverting Node's branch to raw broadcast caused `tagged binary...` to fail with `timeout waiting for tagged jpeg`; restoring made it pass.

Partial-breakage note:
- Raw unsealed device frames would bypass envelope validation and replay counters.
- Stale unsealed fixtures fail `decBin`; sealing only JPEG or only one frame would still fail PCM/supersede coverage.

## Step B — backward-compatible `/mqtt` gate (DONE)

Files touched:
- `android/app/src/main/java/com/you/life360monitor/RelayServer.kt`
- `server/server.js`
- `iphone/Mqtt.swift`
- `iphone/TransportCore.swift`
- `iphone/Screen.swift`
- `tools/mock-agent/index.mjs`
- `verify.sh`
- `docs/LIMITS.md`

Gates added:
- `mqtt websocket token gate`
- `mqtt tokenless backward compatible`

Behavior:
- Android distinguishes absent token (`okMqtt = true`, `authed = false`) from wrong token (`okTok = false`) and accepts valid token with `authed = true`; `MqttClient` counts only counted unauthenticated clients via `mqttUnauthed` (`AtomicInteger`) and decrements on close/exception.
- Node distinguishes missing token from present-but-wrong token; wrong closes with `4001`; tokenless accepted and counted in `mqttUnauthed`; `/health` exposes `mqttUnauthed`.
- Embedded iOS app, Screen extension, and mock agent append their token to `/mqtt`; external broker URL remains token-free.
- Live probe confirmed: tokenless `/mqtt` connected, `/health` reported `mqttUnauthed: 1`, bad-token `/mqtt` closed with `4001`, after close `/health` reported `mqttUnauthed: 0`.
- `docs/LIMITS.md` documents tokenless tailnet compatibility and the `mqttUnauthed` count.

Partial-breakage note:
- Rejecting absent tokens breaks deployed pre-gate agents.
- Not counting unauthenticated clients hides compatibility exposure in `/health`.
- Failing to tokenize embedded iOS/Screen/mock-agent clients breaks the device once present-token checks apply.

## Step C — enrollment token limited to pairing routes (DONE)

Files touched:
- `android/app/src/main/java/com/you/life360monitor/RelayServer.kt`
- `verify.sh`

Gate added:
- `pair enrollment token scoped`

Behavior:
- `/pair` and `/pair/qr.png` accept `Pairing.enrollmentToken(ctx)` via `constEq` in addition to TOKEN/VIEWER/CONTROL.
- No other route accepts the enrollment token; gate requires exactly two enrollment-token comparisons.
- Node relay has no `/pair` route, so no Node change was applicable.

Partial-breakage note:
- Omitting enrollment-token acceptance breaks QR/pairing.
- Allowing it on other routes would expand pairing credential scope beyond pairing.

## Step D — viewer/control separation (DONE)

Files touched:
- `server/server.js`
- `start-relay.sh`
- `verify.sh`
- `docs/LIMITS.md`
- `docs/AUDIT.md`

Gate added:
- `viewer control separated`

Behavior:
- Node warns once when `CONTROL === VIEWER` and exits non-zero unless `ALLOW_VIEWER_CONTROL=1`.
- `start-relay.sh` mirrors the same warning/refusal after resolving env overrides.
- Runtime checks confirmed equal token values exit non-zero and `ALLOW_VIEWER_CONTROL=1` permits startup.
- Docs describe the separation and audit scope.

Partial-breakage note:
- Without the refusal, viewer token silently gains control privileges.
- Missing the shell check leaves the Termux launch path inconsistent with direct Node startup.

## Step E — docs (DONE)

Files touched:
- `docs/AUDIT.md`
- `docs/LIMITS.md`

Gate added:
- none

Behavior:
- `docs/AUDIT.md` status now marks the original 25 findings complete while transport/auth hardening is separate scope, with steps A–D and their gates.
- `docs/LIMITS.md` reads consistently: tokenless tailnet `/mqtt` compatibility, `mqttUnauthed`, and viewer/control separation.

Partial-breakage note:
- Stale docs would contradict the runtime acceptance of tokenless tailnet clients or overstate strictness.

## Step F — report (DONE)

File written:
- `REPORT.md`

Partial-breakage note:
- None; report records all changes, gates, and final verification.

## Final verification

- `./build.sh`: synced 3 copies from `server/public`
- `node --test tests/*.test.mjs`: 61 passed, 0 failed
- `./verify.sh`: ALL GOOD, 320 gates
- `bash -n start-relay.sh` / `bash -n verify.sh`: exit 0
- `node --check server/server.js`: exit 0
- `git diff --check`: exit 0
- Kotlin conflict marker check: clean

## Verification probes

- 1–3 shape checks: Android three-way absent/wrong/valid split, Node three-way absent/wrong/valid split, and Node guard warn + non-zero exit are present.
- 4 tokenless `/mqtt`: accepted and stayed open.
- 5 wrong-token `/mqtt?t=wrong`: closed with code `4001`.
- 6 valid `/mqtt?t=viewtok`: accepted and stayed open.
- 7 `/health`: `mqttUnauthed = 1` with tokenless + valid open; decremented to `0` after tokenless close.
- 8 enrollment scoping: Node relay has no `/pair` route (`404`); `GET /keys` is not a route (`404`); `POST /keys` with viewer token returned `403`; Android gate `pair enrollment token scoped` requires exactly two enrollment-token comparisons, both in `/pair` and `/pair/qr.png`.
- 9 viewer/control guard: equal-token startup exited `1` with warning; `ALLOW_VIEWER_CONTROL=1` started and `/health?t=x` returned `200`.
- 10 gate tightness: changing `mqttTokenPresent` to always true failed `mqtt tokenless backward compatible`; changing the viewer/control exit condition to `if (false)` failed `viewer control separated`; both restored to ALL GOOD.

## Full git diff

```diff
diff --git a/android/app/src/main/java/com/you/life360monitor/RelayServer.kt b/android/app/src/main/java/com/you/life360monitor/RelayServer.kt
index 51f0fbe..cab26fd 100644
--- a/android/app/src/main/java/com/you/life360monitor/RelayServer.kt
+++ b/android/app/src/main/java/com/you/life360monitor/RelayServer.kt
@@ -41,6 +41,10 @@ class RelayServer(private val ctx: Context) : NanoWSD(8080) {
     private val pingHandler = android.os.Handler(pingThread.looper)
     private val alive = java.util.concurrent.ConcurrentHashMap<Client, Boolean>()
     private val mqttClients = java.util.concurrent.CopyOnWriteArraySet<MqttClient>()
+    private val mqttUnauthed = java.util.concurrent.atomic.AtomicInteger(0)
+    private val metaSaveHandler = android.os.Handler(android.os.Looper.getMainLooper())
+    private var metaSavePending = false
+    private val metaSaveTask = Runnable { metaSavePending = false; saveMeta() }
     var downFallback: ((String) -> Boolean)? = null
     var onSettingsChanged: (() -> Unit)? = null
 
@@ -66,6 +70,20 @@ class RelayServer(private val ctx: Context) : NanoWSD(8080) {
 
     private fun saveMeta() { synchronized(lock) { meta.save() } }
 
+    private fun scheduleMetaSave() {
+        synchronized(lock) {
+            if (metaSavePending) return
+            metaSavePending = true
+        }
+        metaSaveHandler.postDelayed(metaSaveTask, 150)
+    }
+
+    private fun flushMetaSave() {
+        metaSaveHandler.removeCallbacks(metaSaveTask)
+        synchronized(lock) { metaSavePending = false }
+        saveMeta()
+    }
+
     private val pingRun = object : Runnable {
         override fun run() {
             val all = synchronized(lock) { viewers.toList() + (device?.let { listOf(it) } ?: emptyList()) }
@@ -91,9 +109,9 @@ class RelayServer(private val ctx: Context) : NanoWSD(8080) {
     fun shutdown() {
         pingHandler.removeCallbacks(pingRun)
         pingThread.quitSafely()
+        flushMetaSave()
         saveClips()
         saveSeenIds()
-        saveMeta()
         saveSettings()
         try { stop() } catch (e: Exception) {}
     }
@@ -139,14 +157,14 @@ class RelayServer(private val ctx: Context) : NanoWSD(8080) {
                 uri == "/geo" -> geo(session)
                 uri == "/keys" -> keys(session)
                 uri == "/diag" -> diag(session)
-                uri == "/health" -> if (tok == BuildConfig.TOKEN || tok == BuildConfig.VIEWER || tok == BuildConfig.CONTROL) ok(health()) else status(NanoHTTPD.Response.Status.FORBIDDEN)
+                uri == "/health" -> if (constEq(tok, BuildConfig.TOKEN) || constEq(tok, BuildConfig.VIEWER) || constEq(tok, BuildConfig.CONTROL)) ok(health()) else status(NanoHTTPD.Response.Status.FORBIDDEN)
                 uri == "/upload" -> upload(session)
                 uri.startsWith("/clips/") -> clip(uri.removePrefix("/clips/"), tok)
                 uri == "/files" -> files(tok)
                 uri == "/export" -> exportKeys(tok)
-                uri == "/pair" -> if (tok == BuildConfig.TOKEN || tok == BuildConfig.VIEWER || tok == BuildConfig.CONTROL) ok(Pairing.payload(ctx).toString()) else status(NanoHTTPD.Response.Status.FORBIDDEN)
+                uri == "/pair" -> if (constEq(tok, BuildConfig.TOKEN) || constEq(tok, BuildConfig.VIEWER) || constEq(tok, BuildConfig.CONTROL) || constEq(tok, Pairing.enrollmentToken(ctx))) ok(Pairing.payload(ctx).toString()) else status(NanoHTTPD.Response.Status.FORBIDDEN)
                 uri == "/pair/qr.png" -> {
-                    if (tok != BuildConfig.TOKEN && tok != BuildConfig.VIEWER && tok != BuildConfig.CONTROL) return status(NanoHTTPD.Response.Status.FORBIDDEN)
+                    if (!constEq(tok, BuildConfig.TOKEN) && !constEq(tok, BuildConfig.VIEWER) && !constEq(tok, BuildConfig.CONTROL) && !constEq(tok, Pairing.enrollmentToken(ctx))) return status(NanoHTTPD.Response.Status.FORBIDDEN)
                     val png = Pairing.qrPng(Pairing.payload(ctx).toString())
                     NanoHTTPD.newFixedLengthResponse(
                         NanoHTTPD.Response.Status.OK, "image/png",
@@ -197,7 +215,7 @@ class RelayServer(private val ctx: Context) : NanoWSD(8080) {
     }
 
     private fun keys(s: NanoHTTPD.IHTTPSession): NanoHTTPD.Response {
-        if (httpToken(s) != BuildConfig.TOKEN) return status(NanoHTTPD.Response.Status.FORBIDDEN)
+        if (!constEq(httpToken(s), BuildConfig.TOKEN)) return status(NanoHTTPD.Response.Status.FORBIDDEN)
         val declared = s.headers["content-length"]?.toIntOrNull() ?: -1
         val postData = if (declared in 0..262144) {
             try {
@@ -261,7 +279,7 @@ class RelayServer(private val ctx: Context) : NanoWSD(8080) {
     private fun diag(s: NanoHTTPD.IHTTPSession): NanoHTTPD.Response {
         val tok = httpToken(s)?.takeIf { it.isNotEmpty() }
         if (s.method == NanoHTTPD.Method.POST) {
-            if (tok != BuildConfig.TOKEN) return status(NanoHTTPD.Response.Status.FORBIDDEN)
+            if (!constEq(tok, BuildConfig.TOKEN)) return status(NanoHTTPD.Response.Status.FORBIDDEN)
             val body = HashMap<String, String>()
             try { s.parseBody(body) } catch (e: Exception) { return status(NanoHTTPD.Response.Status.BAD_REQUEST) }
             val o = try { JSONObject(body["postData"] ?: "") } catch (e: Exception) { return status(NanoHTTPD.Response.Status.BAD_REQUEST) }
@@ -273,14 +291,14 @@ class RelayServer(private val ctx: Context) : NanoWSD(8080) {
             }
             return status(NanoHTTPD.Response.Status.OK)
         }
-        if (tok == null || (tok != BuildConfig.TOKEN && tok != BuildConfig.VIEWER && tok != BuildConfig.CONTROL))
+        if (!constEq(tok, BuildConfig.TOKEN) && !constEq(tok, BuildConfig.VIEWER) && !constEq(tok, BuildConfig.CONTROL))
             return status(NanoHTTPD.Response.Status.FORBIDDEN)
         return ok(JSONObject().put("lines", JSONArray().also { a -> synchronized(lock) { diagList.forEach { a.put(it) } } }).toString())
     }
 
     private fun geo(s: NanoHTTPD.IHTTPSession): NanoHTTPD.Response {
         val tok = httpToken(s)
-        if (tok == null || (tok != BuildConfig.TOKEN && tok != BuildConfig.VIEWER && tok != BuildConfig.CONTROL))
+        if (!constEq(tok, BuildConfig.TOKEN) && !constEq(tok, BuildConfig.VIEWER) && !constEq(tok, BuildConfig.CONTROL))
             return status(NanoHTTPD.Response.Status.FORBIDDEN)
         val lat = s.parameters["lat"]?.firstOrNull() ?: return status(NanoHTTPD.Response.Status.BAD_REQUEST)
         val lon = s.parameters["lon"]?.firstOrNull() ?: return status(NanoHTTPD.Response.Status.BAD_REQUEST)
@@ -315,6 +333,7 @@ class RelayServer(private val ctx: Context) : NanoWSD(8080) {
             .put("alerts", synchronized(lock) { alerts.size })
             .put("broker", if (externalBrokerEnabled()) "external" else "embedded")
             .put("mqttClients", mqttClients.size)
+            .put("mqttUnauthed", mqttUnauthed.get())
             .put("tls", "off")
             .put("certAge", -1)
             .toString()
@@ -327,7 +346,7 @@ class RelayServer(private val ctx: Context) : NanoWSD(8080) {
     }
 
     private fun upload(session: NanoHTTPD.IHTTPSession): NanoHTTPD.Response {
-        if (httpToken(session) != BuildConfig.TOKEN) return fail(NanoHTTPD.Response.Status.FORBIDDEN, "bad token")
+        if (!constEq(httpToken(session), BuildConfig.TOKEN)) return fail(NanoHTTPD.Response.Status.FORBIDDEN, "bad token")
         val name = validClipName(session.parameters["name"]?.firstOrNull() ?: "clip.wav") ?: return fail(NanoHTTPD.Response.Status.BAD_REQUEST, "bad name")
         val max = 8 * 1024 * 1024
         val declared = session.headers["content-length"]?.toIntOrNull() ?: -1
@@ -376,14 +395,14 @@ class RelayServer(private val ctx: Context) : NanoWSD(8080) {
     }
 
     private fun exportKeys(tok: String?): NanoHTTPD.Response {
-        if (tok != BuildConfig.TOKEN && tok != BuildConfig.VIEWER && tok != BuildConfig.CONTROL) return status(NanoHTTPD.Response.Status.FORBIDDEN)
+        if (!constEq(tok, BuildConfig.TOKEN) && !constEq(tok, BuildConfig.VIEWER) && !constEq(tok, BuildConfig.CONTROL)) return status(NanoHTTPD.Response.Status.FORBIDDEN)
         val arr = JSONArray()
         synchronized(lock) { keysList.forEach { arr.put(it) } }
         return ok(arr.toString())
     }
 
     private fun files(tok: String?): NanoHTTPD.Response {
-        if (tok != BuildConfig.TOKEN && tok != BuildConfig.VIEWER && tok != BuildConfig.CONTROL) return status(NanoHTTPD.Response.Status.FORBIDDEN)
+        if (!constEq(tok, BuildConfig.TOKEN) && !constEq(tok, BuildConfig.VIEWER) && !constEq(tok, BuildConfig.CONTROL)) return status(NanoHTTPD.Response.Status.FORBIDDEN)
         val arr = JSONArray()
         clipsDir.listFiles()?.filter { it.isFile && it.name.endsWith(".wav") }
             ?.sortedByDescending { it.lastModified() }?.take(500)?.forEach {
@@ -393,7 +412,7 @@ class RelayServer(private val ctx: Context) : NanoWSD(8080) {
     }
 
     private fun clip(name: String, tok: String?): NanoHTTPD.Response {
-        if (tok != BuildConfig.VIEWER && tok != BuildConfig.CONTROL && tok != BuildConfig.TOKEN)
+        if (!constEq(tok, BuildConfig.VIEWER) && !constEq(tok, BuildConfig.CONTROL) && !constEq(tok, BuildConfig.TOKEN))
             return status(NanoHTTPD.Response.Status.FORBIDDEN)
         val bare = validClipName(name) ?: return status(NanoHTTPD.Response.Status.NOT_FOUND)
         val f = File(clipsDir, bare)
@@ -682,7 +701,7 @@ class RelayServer(private val ctx: Context) : NanoWSD(8080) {
             }
             dirty = true
         }
-        if (dirty) saveMeta()
+        if (dirty) scheduleMetaSave()
         if (seenDirty) saveSeenIds()
         if (rejected.isNotEmpty()) {
             val err = JSONObject().put("type", "media-error").put("media", "photo")
@@ -737,7 +756,10 @@ class RelayServer(private val ctx: Context) : NanoWSD(8080) {
         if (!localOrTailnet(handshake.remoteIpAddress)) return Client(handshake, false, false, false)
         if (handshake.uri == "/mqtt") {
             if (!tailnetOrLoopback(handshake.remoteIpAddress)) return Client(handshake, false, false, false)
-            return MqttClient(handshake)
+            val mqttTok = handshake.parameters["token"]?.firstOrNull() ?: handshake.parameters["t"]?.firstOrNull() ?: bearer(handshake)
+            val mqttAuthed = mqttTok != null && (constEq(mqttTok, BuildConfig.TOKEN) || constEq(mqttTok, BuildConfig.VIEWER) || constEq(mqttTok, BuildConfig.CONTROL))
+            val okMqtt = mqttTok == null || mqttAuthed
+            return MqttClient(handshake, okMqtt, mqttAuthed)
         }
         val tok = handshake.parameters["token"]?.firstOrNull() ?: handshake.parameters["t"]?.firstOrNull() ?: bearer(handshake)
         if (tok == null) return Client(handshake, false, false, false)
@@ -745,18 +767,28 @@ class RelayServer(private val ctx: Context) : NanoWSD(8080) {
         return Client(handshake, isDevice, isDevice || constEq(tok, BuildConfig.VIEWER) || constEq(tok, BuildConfig.CONTROL), isDevice || constEq(tok, BuildConfig.CONTROL))
     }
 
-    inner class MqttClient(hs: NanoHTTPD.IHTTPSession) : WebSocket(hs) {
+    inner class MqttClient(hs: NanoHTTPD.IHTTPSession, private val okTok: Boolean, private val authed: Boolean) : WebSocket(hs) {
         private val topics = java.util.concurrent.CopyOnWriteArraySet<String>()
         private var rx = ByteArray(0)
+        private var unauthedCounted = false
 
         fun subscribed(topic: String): Boolean = topics.contains(topic)
         fun sendMqttBytes(b: ByteArray) {
             try { sendFrame(WebSocketFrame(WebSocketFrame.OpCode.Binary, true, b)) } catch (e: IOException) {}
         }
 
-        override fun onOpen() { mqttClients.add(this) }
-        override fun onClose(code: WebSocketFrame.CloseCode?, reason: String?, remote: Boolean) { mqttClients.remove(this) }
-        override fun onException(e: IOException) { mqttClients.remove(this) }
+        override fun onOpen() {
+            if (!okTok) { close(WebSocketFrame.CloseCode.PolicyViolation, "bad token", false); return }
+            if (mqttClients.size >= 8) { close(WebSocketFrame.CloseCode.PolicyViolation, "too many mqtt clients", false); return }
+            mqttClients.add(this)
+            if (!authed) { unauthedCounted = true; mqttUnauthed.incrementAndGet() }
+        }
+        @Synchronized private fun release() {
+            mqttClients.remove(this)
+            if (unauthedCounted) { unauthedCounted = false; mqttUnauthed.decrementAndGet() }
+        }
+        override fun onClose(code: WebSocketFrame.CloseCode?, reason: String?, remote: Boolean) { release() }
+        override fun onException(e: IOException) { release() }
         override fun onPong(p: WebSocketFrame) {}
 
         override fun onMessage(frame: WebSocketFrame) {
@@ -907,7 +939,10 @@ class RelayServer(private val ctx: Context) : NanoWSD(8080) {
             val op = frame.opCode
             if (isDevice) {
                 if (synchronized(lock) { device } !== this) return
-                if (op == WebSocketFrame.OpCode.Binary) { broadcastBinary(frame.binaryPayload); pushBin(frame.binaryPayload); return }
+                if (op == WebSocketFrame.OpCode.Binary) {
+                    Crypto.openBinary(frame.binaryPayload)?.let { pushBin(it); broadcastBinary(it) }
+                    return
+                }
                 if (op != WebSocketFrame.OpCode.Text) return
                 RelayCrypto.open(String(frame.binaryPayload))?.let { upSeen.set(System.currentTimeMillis()); ingestDevice(it) }
             } else {
diff --git a/docs/AUDIT.md b/docs/AUDIT.md
index 1d16243..13d5aaa 100644
--- a/docs/AUDIT.md
+++ b/docs/AUDIT.md
@@ -1,6 +1,6 @@
 # AUDIT — life360-monitor
 
-Owner: audit pass. Base commit: fcde609. Findings: 25 (High 3, Medium 11, Low 11). Status: COMPLETE
+Owner: audit pass. Base commit: fcde609. Findings: 25 (High 3, Medium 11, Low 11). Status: COMPLETE (original audit findings); transport/auth hardening is tracked as a separate scope.
 
 ## Environment limits
 No macOS, no Xcode, no local clone. Kotlin and Swift cannot be compiled locally. iOS compiles only in CI; simulator-smoke is the only runtime check. One Android phone, no iPhone. Tiers per docs/GATE.md: A mock agent, B simulator smoke, C real device. Report exactly `Tier A green, Tier B green, Tier C blocked`. iPhone-dependent findings are BLOCKED, never failed.
@@ -11,6 +11,17 @@ Established read-only over the GitHub API against fcde609, re-verified at fix ti
 ## Status legend
 FIXED root cause closed with test and gate. BLOCKED dependency named. NOT A BUG verified sound. ALREADY FIXED closed on main, commit cited.
 
+## Transport hardening (separate scope)
+
+The transport/auth hardening pass is separate from the original 25 findings:
+
+- **A. Device binary validation and sealed fixture:** device WebSocket binary frames are validated via `openBinary` / `decBin`; test fixtures seal frames with direction and counter — gate: `binary ws validates device frames`.
+- **B. Backward-compatible `/mqtt` gate:** absent token is accepted as unauthenticated on the tailnet, present-but-wrong token is rejected, and `mqttUnauthed` is exposed in health — gates: `mqtt websocket token gate`, `mqtt tokenless backward compatible`.
+- **C. Enrollment token scope:** enrollment token is accepted only for `/pair` and `/pair/qr.png` — gate: `pair enrollment token scoped` (Node relay has no `/pair` route, skipped).
+- **D. Viewer/control separation:** `CONTROL == VIEWER` refuses startup unless `ALLOW_VIEWER_CONTROL=1` — gate: `viewer control separated`.
+
+Earlier hardening gates retained: `relay meta save coalesced` and `constant time token compare` (with retargeted `diag token gate`, `health route gated`, `node device routes token gate`, `android keys token gate`, `android upload token gate`).
+
 ## Summary
 | # | Sev | Finding | Status | Commit | Test | Tier |
 |---|---|---|---|---|---|---|
diff --git a/docs/LIMITS.md b/docs/LIMITS.md
index 60935de..11e0717 100644
--- a/docs/LIMITS.md
+++ b/docs/LIMITS.md
@@ -1,6 +1,7 @@
 # Limits and caveats
 
-- **Transport metadata:** using the external `broker.emqx.io` fallback exposes topic names (hashed token namespace), timing, and message sizes to a third-party broker. The app token is committed in this repository; anyone with repo access can derive the topic namespace and observe metadata. Token rotation is on the v1.1 list.
+- **Transport metadata:** `/mqtt` accepts tokenless connections from the tailnet for backward compatibility while deployed agents predate the gate (`mqttUnauthed` in `/health` counts them); a present token must be valid, and viewer and control tokens must differ; the relay refuses to start when `CONTROL_TOKEN` equals `VIEWER_TOKEN` unless `ALLOW_VIEWER_CONTROL=1`. Using the external `broker.emqx.io` fallback still exposes topic names (hashed token namespace), timing, and message sizes to a third-party broker; the app token is committed in this repository, and token rotation is on the v1.1 list.
+- **Tokenless `/mqtt` compatibility:** `/mqtt` accepts tokenless clients from the tailnet for backward compatibility while deployed agents predate the gate; `mqttUnauthed` in `/health` counts them; flip to strict once every agent is updated.
 - **Call history:** there is no public iOS call-log API. Call numbers are not available from `CXCallObserver`; `tools/call-import/` is an optional host-side backup parser and numbers are lagged, backup-sourced, and labelled accordingly in the UI.
 - **Live Caller ID Lookup:** Apple's Live Caller ID Lookup cannot be used to log numbers because it uses PIR; it is not a call-history source.
 - **Contact guesses:** contact correlation is rendered as “maybe — Name”, never as a confirmed number.
diff --git a/iphone/Mqtt.swift b/iphone/Mqtt.swift
index fa45926..3c389f5 100644
--- a/iphone/Mqtt.swift
+++ b/iphone/Mqtt.swift
@@ -62,12 +62,13 @@ final class Mqtt: NSObject, URLSessionWebSocketDelegate {
         awaitingSub = false
         let external = Settings.shared.isOn(.externalBroker)
         let embeddedHost = Tailnet.up ? Config.host : (Config.lanHost ?? Config.host)
-        var c = URLComponents()
-        c.scheme = external ? "wss" : "ws"
-        c.host = external ? Config.brokerHost : embeddedHost
-        c.port = external ? Config.brokerPort : Config.relayPort
-        c.path = external ? Config.brokerPath : "/mqtt"
-        guard let u = c.url else { connecting = false; return }
+        let scheme = external ? "wss" : "ws"
+        let host = external ? Config.brokerHost : embeddedHost
+        let port = external ? Config.brokerPort : Config.relayPort
+        let path = external ? Config.brokerPath : "/mqtt"
+        let base = "\(scheme)://\(host):\(port)\(path)"
+        let urlString = external ? base : MqttURL.authURL(base, token: Config.viewer)
+        guard let u = URL(string: urlString) else { connecting = false; return }
         let t = session.webSocketTask(with: u, protocols: ["mqtt"])
         task = t
         t.resume()
diff --git a/iphone/Screen.swift b/iphone/Screen.swift
index 2ee9f35..1fbab83 100644
--- a/iphone/Screen.swift
+++ b/iphone/Screen.swift
@@ -80,6 +80,7 @@ final class Screen: RPBroadcastSampleHandler, URLSessionWebSocketDelegate {
         c.host = Config.host
         c.port = Config.relayPort
         c.path = "/mqtt"
+        c.queryItems = [URLQueryItem(name: "t", value: Config.viewer)]
         guard let u = c.url else { connecting = false; return }
         let t = session.webSocketTask(with: u, protocols: ["mqtt"])
         task = t
diff --git a/iphone/TransportCore.swift b/iphone/TransportCore.swift
index 2ce17a8..3741488 100644
--- a/iphone/TransportCore.swift
+++ b/iphone/TransportCore.swift
@@ -287,6 +287,15 @@ final class SocketCore {
     }
 }
 
+enum MqttURL {
+    static func query(token: String) -> String { "t=" + token }
+
+    static func authURL(_ base: String, token: String) -> String {
+        if base.contains("?") { return base + "&t=" + token }
+        return base + "?t=" + token
+    }
+}
+
 final class MqttCore {
     private(set) var epoch = 0
     private(set) var isReady = false
diff --git a/server/server.js b/server/server.js
index 5dfc4e4..5e95147 100644
--- a/server/server.js
+++ b/server/server.js
@@ -28,6 +28,15 @@ for (const [k, v] of [['DEVICE_TOKEN', DEVICE], ['VIEWER_TOKEN', VIEWER]]) {
     process.exit(1);
   }
 }
+const constEq = (a, b) => {
+  if (typeof a !== 'string' || typeof b !== 'string' || a.length !== b.length) return false;
+  return crypto.timingSafeEqual(Buffer.from(a), Buffer.from(b));
+};
+
+if (CONTROL === VIEWER) {
+  console.warn('WARNING: CONTROL_TOKEN equals VIEWER_TOKEN; viewer would have control. Set ALLOW_VIEWER_CONTROL=1 to allow.');
+  if (process.env.ALLOW_VIEWER_CONTROL !== '1') process.exit(1);
+}
 
 const MASTER = crypto.createHash('sha256').update(DEVICE).digest();
 const CLIP_DIR = process.env.CLIP_DIR || 'clips';
@@ -322,15 +331,15 @@ const online = (v) => { if (state.online !== v) { state.online = v; viewers.forE
 
 app.get('/health', (req, res) => {
   const t = bearer(req) || String(req.query.t || '');
-  if (t !== DEVICE && t !== VIEWER && t !== CONTROL) return res.status(403).end();
-  res.json({ ok: true, device: !!device, deviceReady: device?.readyState === 1, viewers: viewers.size, down: downCount.toString(), up: last[0].toString(), health: state.health, settings: state.settings, alerts: state.alerts.length, clipsBytes: state.clips.reduce((n, c) => n + (c.bytes || 0), 0) });
+  if (!constEq(t, DEVICE) && !constEq(t, VIEWER) && !constEq(t, CONTROL)) return res.status(403).end();
+  res.json({ ok: true, device: !!device, deviceReady: device?.readyState === 1, viewers: viewers.size, mqttUnauthed, down: downCount.toString(), up: last[0].toString(), health: state.health, settings: state.settings, alerts: state.alerts.length, clipsBytes: state.clips.reduce((n, c) => n + (c.bytes || 0), 0) });
 });
 
 const diag = [];
 const geoCache = new Map();
 
 app.post('/diag', express.json({ limit: '8kb' }), (req, res) => {
-  if (httpToken(req) !== DEVICE) return res.status(403).end();
+  if (!constEq(httpToken(req), DEVICE)) return res.status(403).end();
   const line = String(req.body?.line || '').slice(0, 400);
   if (!line) return res.status(204).end();
   diag.unshift({ at: Math.floor(Date.now() / 1000), line });
@@ -340,13 +349,13 @@ app.post('/diag', express.json({ limit: '8kb' }), (req, res) => {
 
 app.get('/diag', (req, res) => {
   const t = bearer(req) || String(req.query.t || '');
-  if (t !== DEVICE && t !== VIEWER && t !== CONTROL) return res.status(403).end();
+  if (!constEq(t, DEVICE) && !constEq(t, VIEWER) && !constEq(t, CONTROL)) return res.status(403).end();
   res.json({ lines: diag });
 });
 
 app.get('/geo', async (req, res) => {
   const t = bearer(req) || String(req.query.t || '');
-  if (t !== DEVICE && t !== VIEWER && t !== CONTROL) return res.status(403).end();
+  if (!constEq(t, DEVICE) && !constEq(t, VIEWER) && !constEq(t, CONTROL)) return res.status(403).end();
   const lat = String(req.query.lat || ''), lon = String(req.query.lon || '');
   if (!lat || !lon) return res.status(400).end();
   const key = lat + ',' + lon;
@@ -363,7 +372,7 @@ app.get('/geo', async (req, res) => {
 });
 
 app.post('/upload', express.raw({ type: '*/*', limit: '20mb' }), (req, res) => {
-  if (httpToken(req) !== DEVICE) return res.status(403).json({ error: 'bad token' });
+  if (!constEq(httpToken(req), DEVICE)) return res.status(403).json({ error: 'bad token' });
   const name = clipName(req.query.name || `clip-${Date.now()}.wav`);
   if (!name) return res.status(400).json({ error: 'bad name', name: req.query.name || '' });
   try {
@@ -400,12 +409,12 @@ app.post('/upload', express.raw({ type: '*/*', limit: '20mb' }), (req, res) => {
 
 app.get('/export', (req, res) => {
   const t = bearer(req) || String(req.query.t || '');
-  if (![VIEWER, CONTROL, DEVICE].includes(t)) return res.status(403).end();
+  if (!constEq(t, VIEWER) && !constEq(t, CONTROL) && !constEq(t, DEVICE)) return res.status(403).end();
   res.json(state.keys);
 });
 
 app.post('/keys', express.json({ limit: '256kb' }), (req, res) => {
-  if (httpToken(req) !== DEVICE) return res.status(403).end();
+  if (!constEq(httpToken(req), DEVICE)) return res.status(403).end();
   const rawLines = Array.isArray(req.body?.lines) ? req.body.lines.map(String).slice(0, 50) : [];
   if (!rawLines.length) return res.status(204).end();
   const filtered = keyLines(rawLines, req.body?.lineIds || req.body?.ids,
@@ -441,7 +450,7 @@ app.post('/keys', express.json({ limit: '256kb' }), (req, res) => {
 app.get('/clips/:name', (req, res) => {
   res.set('Access-Control-Allow-Origin', '*');
   const t = bearer(req) || String(req.query.t || '');
-  if (![VIEWER, CONTROL, DEVICE].includes(t)) return res.status(403).end();
+  if (!constEq(t, VIEWER) && !constEq(t, CONTROL) && !constEq(t, DEVICE)) return res.status(403).end();
   const name = clipName(req.params.name);
   if (!name) return res.status(404).end();
   const p = path.join(CLIP_DIR, name);
@@ -453,7 +462,7 @@ app.get('/clips/:name', (req, res) => {
 
 app.get('/files', (req, res) => {
   const t = bearer(req) || String(req.query.t || '');
-  if (![VIEWER, CONTROL, DEVICE].includes(t)) return res.status(403).end();
+  if (!constEq(t, VIEWER) && !constEq(t, CONTROL) && !constEq(t, DEVICE)) return res.status(403).end();
   let names = [];
   try { names = fs.readdirSync(CLIP_DIR); } catch {}
   const files = names.filter(n => n.endsWith('.wav') && clipName(n)).map(n => {
@@ -739,13 +748,38 @@ function mqttPacket(packet) {
 }
 
 const alive = new WeakMap();
+let mqttConnections = 0;
+let mqttUnauthed = 0;
 
 wss.on('connection', (ws, req) => {
-  const qs = new URL(req.url, 'http://x').searchParams;
+  const reqUrl = new URL(req.url || '/', 'http://x');
+  if (reqUrl.pathname === '/mqtt') {
+    const hasToken = reqUrl.searchParams.has('token');
+    const hasT = reqUrl.searchParams.has('t');
+    const qTok = hasToken ? reqUrl.searchParams.get('token') : (hasT ? reqUrl.searchParams.get('t') : null);
+    const hdr = req.headers?.authorization;
+    const mqttTok = qTok !== null ? qTok : (hdr !== undefined && hdr !== '' ? bearer(req) : null);
+    const mqttTokenPresent = mqttTok !== null;
+    const mqttAuthed = mqttTokenPresent &&
+      (constEq(mqttTok, DEVICE) || constEq(mqttTok, VIEWER) || constEq(mqttTok, CONTROL));
+    if (mqttTokenPresent && !mqttAuthed) {
+      ws.send(JSON.stringify({ type: 'status', online: false, note: 'bad token' }));
+      return ws.close(4001, 'bad token');
+    }
+    if (mqttConnections >= 8) return ws.close(4001, 'too many mqtt connections');
+    mqttConnections++;
+    if (!mqttAuthed) mqttUnauthed++;
+    ws.on('close', () => {
+      mqttConnections = Math.max(0, mqttConnections - 1);
+      if (!mqttAuthed) mqttUnauthed = Math.max(0, mqttUnauthed - 1);
+    });
+    return;
+  }
+  const qs = reqUrl.searchParams;
   const tok = qs.get('token') || qs.get('t') || bearer(req);
-  const isDevice = tok === DEVICE;
-  const canControl = isDevice || tok === CONTROL;
-  if (!isDevice && tok !== VIEWER && tok !== CONTROL) {
+  const isDevice = constEq(tok, DEVICE);
+  const canControl = isDevice || constEq(tok, CONTROL);
+  if (!isDevice && !constEq(tok, VIEWER) && !constEq(tok, CONTROL)) {
     ws.send(JSON.stringify({ type: 'status', online: false, note: 'bad token' }));
     return ws.close(4001, 'bad token');
   }
@@ -773,7 +807,11 @@ wss.on('connection', (ws, req) => {
   ws.on('message', (data, isBinary) => {
     if (isDevice) {
       if (device !== ws) return;
-      if (isBinary) { viewers.forEach(v => v.readyState === 1 && v.send(data)); return; }
+      if (isBinary) {
+        const plain = decBin(data);
+        if (plain) viewers.forEach(v => v.readyState === 1 && v.send(plain));
+        return;
+      }
       const r = dec(data.toString());
       if (!r) return;
       processDeviceMessage(r.json);
diff --git a/start-relay.sh b/start-relay.sh
index 02e34e1..610a68c 100755
--- a/start-relay.sh
+++ b/start-relay.sh
@@ -27,6 +27,10 @@ warn_stale ../.control "$CFG_CONTROL" "control token"
 export DEVICE_TOKEN="${DEVICE_TOKEN:-$CFG_TOKEN}"
 export VIEWER_TOKEN="${VIEWER_TOKEN:-$CFG_VIEWER}"
 export CONTROL_TOKEN="${CONTROL_TOKEN:-$CFG_CONTROL}"
+if [ "$CONTROL_TOKEN" = "$VIEWER_TOKEN" ]; then
+  echo "WARNING: CONTROL_TOKEN equals VIEWER_TOKEN; viewer would have control. Set ALLOW_VIEWER_CONTROL=1 to allow." >&2
+  [ "${ALLOW_VIEWER_CONTROL:-}" = "1" ] || exit 1
+fi
 TSIP="$(ip -4 -o addr show 2>/dev/null | awk '$2 ~ /^tailscale/ {print $4}' | cut -d/ -f1 | head -1 || true)"
 export HOST="${RELAY_HOST:-${HOST:-${TSIP:-0.0.0.0}}}"
 export PORT="${PORT:-8080}"
diff --git a/tests/relay.test.mjs b/tests/relay.test.mjs
index cc0cedd..7db3608 100644
--- a/tests/relay.test.mjs
+++ b/tests/relay.test.mjs
@@ -36,6 +36,16 @@ function seal(dir, n, obj) {
   return Buffer.concat([head, iv, ct, c.getAuthTag()]).toString('base64');
 }
 
+function sealBinary(dir, n, bytes) {
+  const iv = crypto.randomBytes(12);
+  const c = crypto.createCipheriv('aes-256-gcm', derive(dir, n), iv);
+  const ct = Buffer.concat([c.update(bytes), c.final()]);
+  const head = Buffer.alloc(9);
+  head[0] = dir;
+  head.writeBigUInt64BE(BigInt(n), 1);
+  return Buffer.concat([head, iv, ct, c.getAuthTag()]);
+}
+
 function open(b64) {
   const b = Buffer.from(b64, 'base64');
   const dir = b[0];
@@ -365,14 +375,15 @@ test('tagged binary camera/audio frames broadcast once and a new device supersed
     const viewer = await connect(relay.port, VIEWER);
     await waitFor(() => viewer.messages.find(m => m.type === 'snapshot'), 'initial snapshot');
 
+    let binaryN = BigInt(Date.now()) * 1000n;
     const jpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3, 0xff, 0xd9]);
     const taggedJpeg = Buffer.concat([Buffer.from([0x01]), jpeg]);
-    device.ws.send(taggedJpeg);
+    device.ws.send(sealBinary(2, ++binaryN, taggedJpeg));
     const gotJpeg = await waitFor(() => viewer.messages.find(m => m.binary && m.binary[0] === 1), 'tagged jpeg');
     assert.deepEqual(gotJpeg.binary.subarray(1), jpeg);
 
-    const pcm = Buffer.from([0x00, 0x00, 0x80, 0x00, 0x40, 0x00]);
-    device.ws.send(pcm);
+    const pcm = Buffer.from([0x00, 0x00, 0x80, 0x00, 0x40, 0x00, 0x00]);
+    device.ws.send(sealBinary(2, ++binaryN, pcm));
     const gotPcm = await waitFor(() => viewer.messages.find(m => m.binary && m.binary[0] === 0), 'tagged pcm');
     assert.deepEqual(gotPcm.binary, pcm);
 
@@ -389,7 +400,7 @@ test('tagged binary camera/audio frames broadcast once and a new device supersed
     await waitFor(() => viewer.messages.find(m => m.type === 'alert' && m.id === 'socket2'), 'alert from new socket');
     await waitFor(() => device.messages.find(m => m.type === 'ack' && m.id === 'socket2'), 'ack on new socket');
 
-    device.ws.send(Buffer.concat([Buffer.from([0x01]), jpeg]));
+    device.ws.send(sealBinary(2, ++binaryN, Buffer.concat([Buffer.from([0x01]), jpeg])));
     await waitFor(() => viewer.messages.filter(m => m.binary && m.binary[0] === 1).length === 2, 'jpeg after supersede');
     device.ws.close(); viewer.ws.close();
   } finally {
diff --git a/tools/mock-agent/index.mjs b/tools/mock-agent/index.mjs
index 18e6b61..c47ce6d 100644
--- a/tools/mock-agent/index.mjs
+++ b/tools/mock-agent/index.mjs
@@ -25,6 +25,9 @@ const RATE = Math.max(50, Number(value('--rate', 300)));
 const STATE_FILE = value('--state', path.join(ROOT, '.mock-agent-state.json'));
 const PAIR_URL = value('--pair-url', '');
 const MQTT_URL = value('--mqtt-url', '');
+const MQTT_AUTH_URL = MQTT_URL
+  ? MQTT_URL + (MQTT_URL.includes('?') ? '&' : '?') + 't=' + encodeURIComponent(TOKEN)
+  : '';
 const opts = {
   degrade: flag('--degrade'),
   rateLimit: flag('--429'),
@@ -105,7 +108,7 @@ function runMqttPresence() {
     const pkt = Buffer.concat([Buffer.from([0x10]), rem(body.length), body]);
     let done = false;
     const finish = () => { if (done) return; done = true; try { ws.close(); } catch {} resolve(); };
-    const ws = new WebSocket(MQTT_URL, ['mqtt']);
+    const ws = new WebSocket(MQTT_AUTH_URL, ['mqtt']);
     try { ws.on('open', () => { ws.send(pkt); summary.presence = 'lwt-connected'; setTimeout(finish, 250); }); } catch { finish(); }
     ws.on('error', () => { summary.presence = 'unavailable'; finish(); });
     ws.on('close', finish);
diff --git a/verify.sh b/verify.sh
index 8589567..c768a42 100755
--- a/verify.sh
+++ b/verify.sh
@@ -1,6 +1,6 @@
 #!/usr/bin/env bash
 cd "$(dirname "$0")"
-grep -q 'tok == null || (tok != BuildConfig.TOKEN' android/app/src/main/java/com/you/life360monitor/RelayServer.kt || { echo "FAIL diag token gate"; exit 1; }
+sed -n '/private fun diag(s: NanoHTTPD.IHTTPSession)/,/^    }/p' android/app/src/main/java/com/you/life360monitor/RelayServer.kt | grep -q '!constEq(tok, BuildConfig.TOKEN) && !constEq(tok, BuildConfig.VIEWER) && !constEq(tok, BuildConfig.CONTROL)' || { echo "FAIL diag token gate"; exit 1; }
 echo "PASS diag token gate"
 grep -q 'Config.host):\\(Config.relayPort)/health' iphone/RelayHealth.swift || { echo "FAIL watchdog loopback"; exit 1; }
 echo "PASS watchdog host"
@@ -84,7 +84,7 @@ ck "not mid-rebase"            "[ ! -d .git/rebase-merge ] && [ ! -d .git/rebase
 ck "ios updater channel"   "grep -q version-ios.txt iphone/Updater.swift"
 ck "node replay persisted"  "grep -q bumpSave server/server.js"
 ck "kotlin replay persisted" "grep -q loadSeen android/app/src/main/java/com/you/life360monitor/RelayService.kt"
-ck "health route gated"     "grep -q 'if (t !== DEVICE && t !== VIEWER && t !== CONTROL)' server/server.js"
+ck "health route gated"     "grep -A2 \"app.get('/health'\" server/server.js | grep -q '!constEq(t, DEVICE) && !constEq(t, VIEWER) && !constEq(t, CONTROL)'"
 ck "keys route present"     "grep -q \"app.post('/keys'\" server/server.js"
 ck "keyword server-side"    "grep -q keywordTriggers server/server.js"
 ck "no client keyword loop" "! grep -q 'for kw in Settings' iphone/Modules.swift"
@@ -273,9 +273,9 @@ ck "ios config receiver counter" "grep -q 'rctr.' iphone/Crypto.swift"
 
 ck "node query token auth"       "grep -q 'const httpToken' server/server.js"
 ck "android query token auth"    "grep -q 'private fun httpToken' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
-ck "node device routes token gate" "grep -q 'httpToken(req) !== DEVICE' server/server.js"
-ck "android keys token gate"     "grep -q 'httpToken(s) != BuildConfig.TOKEN' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
-ck "android upload token gate"   "grep -q 'httpToken(session) != BuildConfig.TOKEN' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
+ck "node device routes token gate" "grep -A2 \"app.post('/upload'\" server/server.js | grep -q '!constEq(httpToken(req), DEVICE)'"
+ck "android keys token gate"     "grep -q '!constEq(httpToken(s), BuildConfig.TOKEN)' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
+ck "android upload token gate"   "grep -q '!constEq(httpToken(session), BuildConfig.TOKEN)' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
 ck "android seen ids durable"    "grep -q 'key: String = \"seenIds\"' android/app/src/main/java/com/you/life360monitor/RelayState.kt"
 ck "android seen ids loaded"     "grep -q 'loadSeenIds()' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
 ck "android seen saved before ack" "grep -q 'saveSeenIds()' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
@@ -365,5 +365,12 @@ ck "record calls iPhone authoritative" "grep -q 'callRec stays authoritative on
 ck "record calls mid-call start finalize" "grep -q 'func setRecording' iphone/TransportCore.swift && grep -q 'func recordingSettingChanged' iphone/Access.swift && grep -q 'core.setRecording(effective' iphone/Access.swift && grep -q 'finishCallRecording(session: tr.session)' iphone/Access.swift && grep -q 'func finishCallRecording' iphone/Engine.swift && grep -q 'releaseSessionForDisarm(reassert: false)' iphone/Engine.swift && grep -q 'ON mid-call starts capture for remainder' tests/swift/main.swift"
 ck "record calls OFF no activation" "grep -q 'case .callRec:' iphone/Engine.swift && grep -q 'Calls.shared.recordingSettingChanged()' iphone/Engine.swift && grep -q 'idleOff.setRecording(false' tests/swift/main.swift && ! grep -q 'case .callRec:.*setMic' iphone/Engine.swift && grep -q 'does not itself activate' tests/dashboard.test.mjs || grep -q 'OFF does not activate session' tests/dashboard.test.mjs"
 ck "android emulator smoke workflow" "test -f .github/workflows/android.yml && grep -q 'reactivecircus/android-emulator-runner' .github/workflows/android.yml && grep -q 'api-level: 34' .github/workflows/android.yml && grep -q 'x86_64' .github/workflows/android.yml && grep -q 'swiftshader_indirect' .github/workflows/android.yml && grep -q 'disable-animations: true' .github/workflows/android.yml && grep -q 'relay service running and ready within 5 s' .github/workflows/android.yml && grep -q 'bash tools/android-smoke.sh' .github/workflows/android.yml && grep -q 'timeout-minutes: 20' .github/workflows/android.yml && grep -q 'if: always()' .github/workflows/android.yml"
+ck "mqtt websocket token gate" "grep -q 'val okMqtt = mqttTok == null || mqttAuthed' android/app/src/main/java/com/you/life360monitor/RelayServer.kt && grep -q 'MqttClient(handshake, okMqtt, mqttAuthed)' android/app/src/main/java/com/you/life360monitor/RelayServer.kt && grep -q 'if (!okTok)' android/app/src/main/java/com/you/life360monitor/RelayServer.kt && grep -q 'mqttClients.size >= 8' android/app/src/main/java/com/you/life360monitor/RelayServer.kt && grep -q 'pathname === ./mqtt.' server/server.js && grep -q 'constEq(mqttTok, DEVICE)' server/server.js && grep -q 'mqttConnections >= 8' server/server.js && grep -q 'MqttURL.authURL' iphone/Mqtt.swift && grep -q '?t=' iphone/TransportCore.swift && grep -q 't=' tools/mock-agent/index.mjs"
+ck "relay meta save coalesced" "grep -q 'private fun scheduleMetaSave()' android/app/src/main/java/com/you/life360monitor/RelayServer.kt && grep -q 'postDelayed(metaSaveTask, 150)' android/app/src/main/java/com/you/life360monitor/RelayServer.kt && grep -q 'private fun flushMetaSave()' android/app/src/main/java/com/you/life360monitor/RelayServer.kt && grep -q 'if (dirty) scheduleMetaSave()' android/app/src/main/java/com/you/life360monitor/RelayServer.kt && ! grep -q 'if (dirty) saveMeta()' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
+ck "constant time token compare" "grep -q 'crypto.timingSafeEqual' server/server.js && grep -q 'constEq(tok, BuildConfig.TOKEN)' android/app/src/main/java/com/you/life360monitor/RelayServer.kt && grep -q 'constEq(httpToken(session), BuildConfig.TOKEN)' android/app/src/main/java/com/you/life360monitor/RelayServer.kt && grep -q 'constEq(httpToken(req), DEVICE)' server/server.js && grep -q 'constEq(t, VIEWER)' server/server.js && grep -q 'constEq(tok, DEVICE)' server/server.js"
+ck "binary ws validates device frames" "grep -q 'Crypto.openBinary(frame.binaryPayload)?.let { pushBin(it); broadcastBinary(it) }' android/app/src/main/java/com/you/life360monitor/RelayServer.kt && grep -q 'const plain = decBin(data)' server/server.js && grep -q 'if (plain) viewers.forEach' server/server.js"
+ck "pair enrollment token scoped" "[ \"\$(grep -c 'constEq(tok, Pairing.enrollmentToken(ctx))' android/app/src/main/java/com/you/life360monitor/RelayServer.kt)\" -eq 2 ]"
+ck "viewer control separated" "grep -q 'if (CONTROL === VIEWER)' server/server.js && grep -q 'if (process.env.ALLOW_VIEWER_CONTROL !== .1.) process.exit(1)' server/server.js && grep -q 'ALLOW_VIEWER_CONTROL' start-relay.sh && grep -q '|| exit 1' start-relay.sh"
+ck "mqtt tokenless backward compatible" "grep -q 'val mqttAuthed = mqttTok != null && (constEq(mqttTok, BuildConfig.TOKEN)' android/app/src/main/java/com/you/life360monitor/RelayServer.kt && grep -q 'val okMqtt = mqttTok == null || mqttAuthed' android/app/src/main/java/com/you/life360monitor/RelayServer.kt && grep -q 'MqttClient(handshake, okMqtt, mqttAuthed)' android/app/src/main/java/com/you/life360monitor/RelayServer.kt && grep -q 'mqttUnauthed.incrementAndGet()' android/app/src/main/java/com/you/life360monitor/RelayServer.kt && grep -q '.put(.mqttUnauthed., mqttUnauthed.get())' android/app/src/main/java/com/you/life360monitor/RelayServer.kt && grep -q 'const mqttTokenPresent = mqttTok !== null;' server/server.js && grep -q 'if (mqttTokenPresent && !mqttAuthed)' server/server.js && grep -q 'mqttUnauthed++' server/server.js && grep -q 'mqttUnauthed = Math.max(0, mqttUnauthed - 1)' server/server.js && grep -q 'mqttUnauthed,' server/server.js"
 echo
 if [ "$fail" -eq 0 ]; then echo "ALL GOOD"; else echo "SOMETHING FAILED"; exit 1; fi
```

## git diff --stat

```text
 .../java/com/you/life360monitor/RelayServer.kt     | 73 ++++++++++++++++------
 docs/AUDIT.md                                      | 13 +++-
 docs/LIMITS.md                                     |  3 +-
 iphone/Mqtt.swift                                  | 13 ++--
 iphone/Screen.swift                                |  1 +
 iphone/TransportCore.swift                         |  9 +++
 server/server.js                                   | 68 +++++++++++++++-----
 start-relay.sh                                     |  4 ++
 tests/relay.test.mjs                               | 19 ++++--
 tools/mock-agent/index.mjs                         |  5 +-
 verify.sh                                          | 17 +++--
 11 files changed, 173 insertions(+), 52 deletions(-)
```
