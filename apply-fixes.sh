#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
[ -d .git ] || { echo "not a git repo"; exit 1; }
git diff --quiet || { echo "tree dirty - commit or stash first"; exit 1; }

python3 - <<'PY'
import pathlib, sys

def sub(p, old, new):
    f = pathlib.Path(p); t = f.read_text()
    if old not in t: sys.exit(f"ANCHOR MISSING in {p}:\n---\n{old[:200]}\n---")
    f.write_text(t.replace(old, new, 1))
    print(f"patched {p}")

sub("iphone/Crypto.swift", """        lock.lock()
        let seen = last[dir] ?? 0
        guard n > seen || seen - n > window else { lock.unlock(); return nil }
        last[dir] = n
        lock.unlock()
        guard let box = try? AES.GCM.SealedBox(combined: raw.dropFirst(9)),
              let p = try? AES.GCM.open(box, using: derive(dir, n)) else { return nil }
        return String(data: p, encoding: .utf8)""",
"""        lock.lock(); defer { lock.unlock() }
        let seen = last[dir] ?? 0
        guard n > seen || seen - n > window else { return nil }
        guard let box = try? AES.GCM.SealedBox(combined: raw.dropFirst(9)),
              let p = try? AES.GCM.open(box, using: derive(dir, n)) else { return nil }
        last[dir] = max(seen, n)
        return String(data: p, encoding: .utf8)""")

sub("android/app/src/main/java/com/you/life360monitor/Crypto.kt", """            val seen = downSeen[dir.toInt()]
            if (n > seen || seen - n > window) {
                downSeen[dir.toInt()] = n
                val c = Cipher.getInstance("AES/GCM/NoPadding")
                c.init(Cipher.DECRYPT_MODE, SecretKeySpec(derive(dir, n), "AES"),
                       GCMParameterSpec(128, raw.copyOfRange(9, 21)))
                String(c.doFinal(raw, 21, raw.size - 21))
            } else null""",
"""            val seen = downSeen[dir.toInt()]
            if (n <= seen && seen - n <= window) return null
            val c = Cipher.getInstance("AES/GCM/NoPadding")
            c.init(Cipher.DECRYPT_MODE, SecretKeySpec(derive(dir, n), "AES"),
                   GCMParameterSpec(128, raw.copyOfRange(9, 21)))
            val plain = String(c.doFinal(raw, 21, raw.size - 21))
            downSeen[dir.toInt()] = maxOf(seen, n)
            plain""")

sub("android/app/src/main/java/com/you/life360monitor/RelayCrypto.kt", """        val seen = upSeen[dir.toInt()]
        if (n <= seen && seen - n <= window) return null
        upSeen[dir.toInt()] = n
        saveSeen()
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(derive(dir, n), "AES"),
               GCMParameterSpec(128, raw.copyOfRange(9, 21)))
        String(c.doFinal(raw, 21, raw.size - 21))""",
"""        val seen = upSeen[dir.toInt()]
        if (n <= seen && seen - n <= window) return null
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, SecretKeySpec(derive(dir, n), "AES"),
               GCMParameterSpec(128, raw.copyOfRange(9, 21)))
        val plain = String(c.doFinal(raw, 21, raw.size - 21))
        upSeen[dir.toInt()] = maxOf(seen, n)
        saveSeen()
        plain""")

sub("server/server.js", "    last[dir] = n;\n", "    last[dir] = n > last[dir] ? n : last[dir];\n")
PY

git add -A && git commit -qm "crypto: authenticate before advancing the replay counter"
echo "== G1 committed"

python3 - <<'PY'
import pathlib, sys
def sub(p, old, new):
    f = pathlib.Path(p); t = f.read_text()
    if old not in t: sys.exit(f"ANCHOR MISSING in {p}:\n---\n{old[:200]}\n---")
    f.write_text(t.replace(old, new, 1)); print(f"patched {p}")

R = "android/app/src/main/java/com/you/life360monitor/RelayServer.kt"

sub(R, """        if (tok != null && tok != BuildConfig.TOKEN && tok != BuildConfig.VIEWER && tok != BuildConfig.CONTROL)
            return status(NanoHTTPD.Response.Status.FORBIDDEN)""",
"""        if (tok == null || (tok != BuildConfig.TOKEN && tok != BuildConfig.VIEWER && tok != BuildConfig.CONTROL))
            return status(NanoHTTPD.Response.Status.FORBIDDEN)""")

sub(R, """    private fun geo(s: NanoHTTPD.IHTTPSession): NanoHTTPD.Response {
        val lat = s.parameters["lat"]?.firstOrNull() ?: return status(NanoHTTPD.Response.Status.BAD_REQUEST)
        val lon = s.parameters["lon"]?.firstOrNull() ?: return status(NanoHTTPD.Response.Status.BAD_REQUEST)
        val key = "$lat,$lon"
        geoCache[key]?.let { return ok(JSONObject().put("display_name", it).toString()) }""",
"""    private fun geo(s: NanoHTTPD.IHTTPSession): NanoHTTPD.Response {
        val tok = bearer(s) ?: s.parameters["t"]?.firstOrNull()
        if (tok == null || (tok != BuildConfig.TOKEN && tok != BuildConfig.VIEWER && tok != BuildConfig.CONTROL))
            return status(NanoHTTPD.Response.Status.FORBIDDEN)
        val lat = s.parameters["lat"]?.firstOrNull() ?: return status(NanoHTTPD.Response.Status.BAD_REQUEST)
        val lon = s.parameters["lon"]?.firstOrNull() ?: return status(NanoHTTPD.Response.Status.BAD_REQUEST)
        val key = "$lat,$lon"
        synchronized(lock) { geoCache[key] }?.let { return ok(JSONObject().put("display_name", it).toString()) }""")

sub(R, """            if (name.isNotEmpty()) { if (geoCache.size > 500) geoCache.clear(); geoCache[key] = name }""",
"""            if (name.isNotEmpty()) synchronized(lock) {
                if (geoCache.size > 500) geoCache.clear()
                geoCache[key] = name
            }""")

sub(R, """        return Client(handshake, isDevice, isDevice || tok == BuildConfig.VIEWER || tok == BuildConfig.CONTROL)
    }

    inner class Client(
        hs: NanoHTTPD.IHTTPSession,
        private val isDevice: Boolean,
        private val okTok: Boolean
    ) : WebSocket(hs) {""",
"""        return Client(handshake, isDevice,
            isDevice || tok == BuildConfig.VIEWER || tok == BuildConfig.CONTROL,
            isDevice || tok == BuildConfig.CONTROL)
    }

    inner class Client(
        hs: NanoHTTPD.IHTTPSession,
        private val isDevice: Boolean,
        private val okTok: Boolean,
        private val canControl: Boolean
    ) : WebSocket(hs) {""")

sub(R, """                if (op != WebSocketFrame.OpCode.Text) return
                val t = String(frame.binaryPayload)""",
"""                if (op != WebSocketFrame.OpCode.Text) return
                if (!canControl) return
                val t = String(frame.binaryPayload)""")

H = "server/public/index.html"
sub(H, """var TOK = (function () { try { var u = new URLSearchParams(location.search).get('t'); if (u) { localStorage.setItem('l360.tok', u); return u; } } catch (e) {} return localStorage.getItem('l360.tok') || ''; })();
var ws;""",
"""var TOK = (function () { try { var u = new URLSearchParams(location.search).get('t'); if (u) { localStorage.setItem('l360.tok', u); return u; } } catch (e) {} return localStorage.getItem('l360.tok') || ''; })();
if (!TOK && window.Android && window.Android.token) TOK = window.Android.token();
var ws;""")

sub(H, "fetch((location.protocol === 'file:' ? 'http://127.0.0.1:8080' : '') + '/geo?lat=' + lat + '&lon=' + lng)",
       "fetch((location.protocol === 'file:' ? 'http://127.0.0.1:8080' : '') + '/geo?lat=' + lat + '&lon=' + lng + (TOK ? '&t=' + encodeURIComponent(TOK) : ''))")

sub("verify.sh", """grep -q 'tok != null && tok != BuildConfig.TOKEN' android/app/src/main/java/com/you/life360monitor/RelayServer.kt || { echo "FAIL diag token gate"; exit 1; }""",
"""grep -q 'tok == null || (tok != BuildConfig.TOKEN' android/app/src/main/java/com/you/life360monitor/RelayServer.kt || { echo "FAIL diag token gate"; exit 1; }""")
PY

git add -A && git commit -qm "relay: fail-closed diag, viewer/control split, authed geo"
echo "== G2 committed"

python3 - <<'PY'
import pathlib, sys
def sub(p, old, new):
    f = pathlib.Path(p); t = f.read_text()
    if old not in t: sys.exit(f"ANCHOR MISSING in {p}:\n---\n{old[:200]}\n---")
    f.write_text(t.replace(old, new, 1)); print(f"patched {p}")
sub("android/app/src/main/java/com/you/life360monitor/RelayService.kt",
    "                    val plain = Crypto.open(String(p)) ?: String(p)\n",
    "                    val plain = Crypto.open(String(p)) ?: return\n")
sub("verify.sh",
    """ck "plaintext fallback"        "grep -q 'Crypto.open(String(p)) ?: String(p)' android/app/src/main/java/com/you/life360monitor/RelayService.kt\"""",
    """ck "no plaintext fallback"     "! grep -q 'Crypto.open(String(p)) ?: String(p)' android/app/src/main/java/com/you/life360monitor/RelayService.kt\"""")
PY

git add -A && git commit -qm "mqtt: drop the plaintext fallback"
echo "== G3 committed"

python3 - <<'PY'
import pathlib, sys
def sub(p, old, new):
    f = pathlib.Path(p); t = f.read_text()
    if old not in t: sys.exit(f"ANCHOR MISSING in {p}:\n---\n{old[:200]}\n---")
    f.write_text(t.replace(old, new, 1)); print(f"patched {p}")

S = "android/app/src/main/java/com/you/life360monitor/RelayService.kt"
sub(S, """        wake = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "life360monitor:relay")
        wake?.acquire(10 * 60_000L)""",
"""        wake = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "life360monitor:relay")
        wake?.acquire()""")

sub(S, """    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startServer()""",
"""    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (wake?.isHeld != true) wake?.acquire()
        startServer()""")

sub("android/app/src/main/java/com/you/life360monitor/MainActivity.kt",
"""    override fun onDestroy() { h.removeCallbacks(drain); web = null; if (RelayService.webView === web) RelayService.webView = null; super.onDestroy() }""",
"""    override fun onDestroy() {
        h.removeCallbacks(drain)
        if (RelayService.webView === web) RelayService.webView = null
        web = null
        super.onDestroy()
    }""")

sub("android/app/src/main/java/com/you/life360monitor/RelaySupervisor.kt",
"""            healthy()                   -> { fails = 0; set(State.UP, ""); schedule(POLL_MS); return }""",
"""            healthy()                   -> { fails = 0; attempts = 0; set(State.UP, ""); schedule(POLL_MS); return }""")
PY

git add -A && git commit -qm "service: hold the wakelock, release the webview, reset backoff"
echo "== G4 committed"

python3 - <<'PY'
import pathlib, sys
def sub(p, old, new):
    f = pathlib.Path(p); t = f.read_text()
    if old not in t: sys.exit(f"ANCHOR MISSING in {p}:\n---\n{old[:200]}\n---")
    f.write_text(t.replace(old, new, 1)); print(f"patched {p}")

H = "server/public/index.html"

sub(H, """.alert { background:#131a22; border-left:3px solid #475569;
.alert.a-err { border-left-color:#ef4444; }
.alert.a-ok { border-left-color:#475569; } border-radius:8px; padding:8px; margin:4px 0; font-size:13px; }""",
""".alert { background:#131a22; border-left:3px solid #475569; border-radius:8px; padding:8px; margin:4px 0; font-size:13px; cursor:pointer; }
.alert.a-err { border-left-color:#ef4444; }
.alert.a-ok { border-left-color:#475569; }""")

sub(H, "#detail.on { display:block; }\n.alert { cursor:pointer; }\n", "#detail.on { display:block; }\n")

sub(H, "ws = new WebSocket((location.protocol === 'https:' ? 'wss' : 'ws') + '://' + location.host + '/?token=' + encodeURIComponent(TOK));",
       "ws = new WebSocket((location.protocol === 'https:' ? 'wss' : 'ws') + '://' + location.host + '/?token=' + encodeURIComponent(TOK));\nws.binaryType = 'arraybuffer';")

sub(H, """head.innerHTML = '<div>' + hhmm(c.t) + ' ' + safe + (c.d ? ' [' + safe + ']' : '') + '</div>' + (src ? '<audio controls preload="none" style="width:100%;height:32px"></audio>' : '');""",
"""head.innerHTML = '<div>' + hhmm(c.t) + ' ' + safe + (c.d ? ' [' + String(c.d).replace(/[&<>"']/g, function (m) { return ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'})[m]; }) + ']' : '') + '</div>' + (src ? '<audio controls preload="none" style="width:100%;height:32px"></audio>' : '');""")

sub(H, "document.getElementById('recentre').onclick = function () { if (!last) { setStatus('no fix yet'); return; } window.__centred = 1; map.setView([last.lat, last.lng], 16); };",
       "document.getElementById('recentre').onclick = function () { if (!last || !map) { setStatus('no fix yet'); return; } window.__centred = 1; map.setView([last.lat, last.lng], 16); };")

sub(H, "ws.onclose = function () { setTimeout(function () { location.reload(); }, 2000); };",
       "var closes = 0;\nws.onclose = function () { closes++; setTimeout(function () { location.reload(); }, Math.min(2000 * closes, 30000)); };")

sub(H, "function persist() { lsSet('l360.shots', state.shots); lsSet('l360.alerts', state.alerts); lsSet('l360.clips', state.clips); lsSet('l360.log', state.log); }",
       "function persist() { lsSet('l360.shots', state.shots.slice(0, 3)); lsSet('l360.alerts', state.alerts); lsSet('l360.clips', state.clips); lsSet('l360.log', state.log); }")

sub(H, "d.textContent = (o.at ? hhmm(o.at) : '--') + ' MT  ' + String(o.line || '');",
       "d.textContent = (o.at ? hhmm(o.at * 1000) : '--') + ' MT  ' + String(o.line || '');")

sub("android/app/src/main/java/com/you/life360monitor/RelayServer.kt",
    '.put("at", System.currentTimeMillis()).put("line", line)',
    '.put("at", System.currentTimeMillis() / 1000).put("line", line)')

sub("android/app/src/main/java/com/you/life360monitor/RelayServer.kt",
    '.put("feature", "keywordTriggers").put("ok", true).put("at", System.currentTimeMillis())',
    '.put("feature", "keywordTriggers").put("ok", true).put("at", System.currentTimeMillis() / 1000)')

sub("server/server.js",
    "feature: 'keywordTriggers', ok: true, at: Date.now() }",
    "feature: 'keywordTriggers', ok: true, at: Math.floor(Date.now() / 1000) }")
PY

git add -A && git commit -qm "dashboard: binary frames, css, timestamps, quota"
echo "== G5 committed"

cat > build.sh <<'SH'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
for f in public/index.html public/status.js; do
  cp "server/$f" "android/app/src/main/assets/${f#public/}"
  cp "server/$f" "android/app/src/main/assets/public/${f#public/}"
done
echo "synced 3 copies from server/public"
SH
chmod +x build.sh
bash build.sh

python3 - <<'PY'
import pathlib
p = pathlib.Path("verify.sh"); t = p.read_text()
anchor = 'echo\n[ "$fail" -eq 0 ]'
assert anchor in t
add = r'''ck "binaryType set"        "grep -q \"ws.binaryType = 'arraybuffer'\" server/public/index.html"
ck "counter after auth"    "grep -q 'last\[dir\] = max(seen, n)' iphone/Crypto.swift"
ck "kotlin counter after auth" "grep -q 'maxOf(seen, n)' android/app/src/main/java/com/you/life360monitor/Crypto.kt"
ck "wakelock no timeout"   "grep -q 'wake?.acquire()' android/app/src/main/java/com/you/life360monitor/RelayService.kt"
ck "viewer cannot control" "grep -q 'if (!canControl) return' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "webview order"         "[ \"\$(grep -n 'RelayService.webView === web' android/app/src/main/java/com/you/life360monitor/MainActivity.kt | cut -d: -f1)\" -lt \"\$(grep -n '^        web = null' android/app/src/main/java/com/you/life360monitor/MainActivity.kt | cut -d: -f1)\" ]"
ck "shell syntax"          "for s in *.sh; do bash -n \"\$s\" || exit 1; done"
ck "node syntax"           "node --check server/server.js"
if command -v swiftc >/dev/null 2>&1; then
  ck "swift parses"        "for s in iphone/*.swift; do swiftc -parse \"\$s\" 2>/dev/null || exit 1; done"
fi

'''
p.write_text(t.replace(anchor, add + anchor, 1))
print("verify.sh extended")
PY

git add -A && git commit -qm "build: single dashboard source, real static gate"
echo "== G6 committed"

bash verify.sh
