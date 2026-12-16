#!/usr/bin/env bash
cd "$(dirname "$0")"
grep -q 'tok == null || (tok != BuildConfig.TOKEN' android/app/src/main/java/com/you/life360monitor/RelayServer.kt || { echo "FAIL diag token gate"; exit 1; }
echo "PASS diag token gate"
grep -q 'Config.host):\\(Config.relayPort)/health' iphone/RelayHealth.swift || { echo "FAIL watchdog loopback"; exit 1; }
echo "PASS watchdog host"
test -f iphone/Diag.swift || { echo "FAIL diag.swift"; exit 1; }
grep -q "Diag.log(\"register ok=" iphone/App.swift || { echo "FAIL diag callsite"; exit 1; }
echo "PASS diag callsites"
grep -q '"/diag" -> diag' android/app/src/main/java/com/you/life360monitor/RelayServer.kt || { echo "FAIL diag route"; exit 1; }
echo "PASS diag route"
[ ! -e iphone/Relay.swift.bak ] || { echo "FAIL stale bak file"; exit 1; }
echo "PASS no stale bak"
# bgrefresh
python3 - <<'PY2'
import re,pathlib
pl=pathlib.Path('project.yml').read_text(); ap=pathlib.Path('iphone/App.swift').read_text()
i=re.search(r'BGTaskSchedulerPermittedIdentifiers:\s*\[([^\]]+)\]',pl).group(1).split(',')[0].strip().strip('"\'')
assert 'static let refreshID = "%s"'%i in ap, "refreshID drift"
assert 'UIBackgroundModes: [audio, location, fetch]' in pl, "fetch mode missing"
assert 'expirationHandler = {' in ap, "expirationHandler unset"
PY2

fail=0
ck() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi; }

ck "Config has viewer"         "grep -q 'static let viewer' iphone/Config.swift"
ck "Config has control"        "grep -q 'static let control' iphone/Config.swift"
ck "topics use hashed ns"      "grep -q 'upTopic.*ns)' iphone/Config.swift"
ck "Crypto is v2 (HKDF)"       "grep -q HKDF iphone/Crypto.swift"
ck "tokens match both sides"   "[ \"\$(grep -oE '[a-f0-9]{48}' iphone/Config.swift | head -1)\" = \"\$(grep -oE '[a-f0-9]{48}' android/app/build.gradle.kts | head -1)\" ]"
ck "versionCode >= 7"          "[ \"\$(grep -oE 'versionCode = [0-9]+' android/app/build.gradle.kts | grep -oE '[0-9]+')\" -ge 7 ]"
ck "ext targets declared"      "grep -q 'ivory1607.screen' project.yml && grep -q 'ivory1607.keyboard' project.yml"
ck "storage perm"              "grep -q WRITE_EXTERNAL_STORAGE android/app/src/main/AndroidManifest.xml"
ck "battery perm"              "grep -q REQUEST_IGNORE_BATTERY_OPTIMIZATIONS android/app/src/main/AndroidManifest.xml"
ck "no plaintext fallback"     "! grep -q 'Crypto.open(String(p)) ?: String(p)' android/app/src/main/java/com/you/life360monitor/RelayService.kt"
ck "battery prompt"            "grep -q ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS android/app/src/main/java/com/you/life360monitor/MainActivity.kt"
ck "ios signs from secrets"    "grep -q SIGN_P12_B64 .github/workflows/ios.yml"
ck "pages step present"        "grep -q 'publish pages' .github/workflows/ios.yml"
ck "publish url fixed"         "grep -q browserDownloadUrl publish-ipa.sh"
ck "configure handles secrets" "grep -q 'VIEW=' configure.sh"
ck "no stray root ipa"         "[ ! -e Life360-signed.ipa ]"
ck "no stray version-ios.txt"  "[ ! -e version-ios.txt ]"
ck "tailnet probe"       "grep -q '100.64.0.0/10' iphone/Tailnet.swift"
ck "health probe"        "grep -q '/health' iphone/RelayHealth.swift"
ck "android accepts cmd" "grep -q relayUp android/app/src/main/java/com/you/life360monitor/RelayService.kt"
ck "watchdog default on" "grep -q 'case .relayWatchdog: return true' iphone/Settings.swift"
ck "no conflict markers" "! grep -rq '^<<<<<<<' iphone android server"
ck "clip pcm16"        "grep -q 'func pcm16' iphone/Engine.swift"
ck "health cors header" "grep -q Access-Control-Allow-Origin android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "supervisor sends token" "grep -q setRequestProperty android/app/src/main/java/com/you/life360monitor/RelaySupervisor.kt"
ck "status uses absolute"   "grep -q 127.0.0.1:8080 server/public/status.js"
ck "audio mute control"  "grep -q 'Audio ON' server/public/index.html"
ck "all dashboard copies match" "[ \"\$(md5sum < android/app/src/main/assets/index.html)\" = \"\$(md5sum < server/public/index.html)\" ] && [ \"\$(md5sum < android/app/src/main/assets/public/index.html)\" = \"\$(md5sum < server/public/index.html)\" ]"
ck "webview cache bust"   "grep -q LOAD_NO_CACHE android/app/src/main/java/com/you/life360monitor/MainActivity.kt"
ck "status.js in assets"   "[ -s android/app/src/main/assets/status.js ]"
ck "loc accepts lon"      "grep -q 'm.lng !== undefined ? m.lng : m.lon' server/public/index.html"
ck "geofence lon"      "grep -q 'lon: p.lng' server/public/index.html"
ck "ios build stamp"   "grep -q 'stamp build number' .github/workflows/ios.yml"
ck "keystore pinned"         "[ -s android/debug.keystore ]"
ck "ios stamp block scalar"   "sed -n '/name: stamp build number/,+1p' .github/workflows/ios.yml | grep -q 'run: |'"
ck "pages pushes branch"     "grep -q 'HEAD:gh-pages' .github/workflows/ios.yml"
ck "clip queue serial"       "grep -q 'guard let small = self.down.process(copy)' iphone/Engine.swift"
ck "outbox gates send"       "grep -q 'Sock.shared.isUp || Mqtt.shared.isReady else { return }' iphone/App.swift"
ck "stop clears always"      "grep -q manualStop iphone/Engine.swift"
ck "proto 2"                 "grep -q 'private let proto = 2' iphone/Relay.swift"
ck "relay prepare on queue"   "grep -q 'audioQ.async { self.down.prepare' iphone/Relay.swift"
ck "sock single connect"      "grep -q 'guard !connecting else { return }' iphone/Sock.swift"
ck "relay retry bind"        "grep -q 'private fun startServer()' android/app/src/main/java/com/you/life360monitor/RelayService.kt"
ck "clip retention"          "grep -q 'fun sweep()' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "notify debounce"         "grep -q lastNote android/app/src/main/java/com/you/life360monitor/MainActivity.kt"
ck "no backup"               "grep -q allowBackup android/app/src/main/AndroidManifest.xml"
ck "clip name unique"         "grep -q 'prefix(4).lowercased()).wav' iphone/Engine.swift"
ck "upload ceiling"           "grep -q PAYLOAD_TOO_LARGE android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "clip length clamp"        "grep -q 'min(max(x, 5), 300)' iphone/Settings.swift"
ck "status bar wired"          "grep -q status.js server/public/index.html"
ck "status bar wired app"      "grep -q status.js android/app/src/main/assets/public/index.html"
ck "health always sends"      "grep -q '\"push\": Settings.shared.isOn(.pushAlerts)' iphone/Settings.swift"
ck "geofence capped"          "grep -q 'want.prefix(20)' iphone/Engine.swift"
ck "outbox capped"            "grep -q maxBytes iphone/App.swift"
ck "not mid-rebase"            "[ ! -d .git/rebase-merge ] && [ ! -d .git/rebase-apply ]"

ck "ios updater channel"   "grep -q version-ios.txt iphone/Updater.swift"
ck "node replay persisted"  "grep -q bumpSave server/server.js"
ck "kotlin replay persisted" "grep -q loadSeen android/app/src/main/java/com/you/life360monitor/RelayService.kt"
ck "health route gated"     "grep -q 'if (t !== DEVICE && t !== VIEWER && t !== CONTROL)' server/server.js"
ck "keys route present"     "grep -q \"app.post('/keys'\" server/server.js"
ck "keyword server-side"    "grep -q keywordTriggers server/server.js"
ck "no client keyword loop" "! grep -q 'for kw in Settings' iphone/Modules.swift"
ck "status token source"    "grep -q 'l360.tok' server/public/status.js"
ck "browser websocket"      "grep -q 'new WebSocket' server/public/index.html"
ck "browser websocket app"  "grep -q 'new WebSocket' android/app/src/main/assets/public/index.html"
ck "dashboard copies match" "[ \"\$(md5sum < server/public/index.html)\" = \"\$(md5sum < android/app/src/main/assets/public/index.html)\" ]"
ck "tailnet bind"           "grep -q TSIP start-relay.sh"
ck "kotlin health gate"     "grep -q FORBIDDEN android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "crypto length guard"    "grep -q 'raw.size < 37' android/app/src/main/java/com/you/life360monitor/Crypto.kt"
ck "kotlin alert history"   "grep -q 'alerts.addFirst' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "no tmp paths in scripts" "! grep -q '/tmp/' publish-ipa.sh start-relay.sh configure.sh"

ck "audio mute control" "grep -q 'Audio ON' server/public/index.html"
ck "motion arm toggle"  "grep -q motionArm iphone/Settings.swift"
ck "call arms mic"      "grep -q callRec iphone/Access.swift"
ck "fence arms mic"     "grep -q 'listen(seconds: 60)' iphone/Engine.swift"
ck "keyword arms mic"   "grep -q 'cmd: .listen.' server/server.js"
ck "notif copy"         "grep -q 'Background sync' android/app/src/main/java/com/you/life360monitor/RelayService.kt"
ck "mountain tz"        "grep -q America/Denver server/public/index.html"
ck "shot strip"         "grep -q renderShots server/public/index.html"

ck "relay probe authed" "grep -q Config.viewer iphone/RelayHealth.swift"

ck "relay keys route" "grep -q '/keys' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"

ck "call record toggle" "grep -q callRec iphone/Settings.swift"

ck "bg refresh" "grep -q BGAppRefreshTaskRequest iphone/App.swift"
ck "bg identifier" "grep -q cassava.l360.refresh project.yml"

ck "binaryType set"        "grep -q \"ws.binaryType = 'arraybuffer'\" server/public/index.html"
ck "counter after auth"    "grep -q 'last\[dir\] = max(seen, n)' iphone/Crypto.swift"
ck "kotlin counter after auth" "grep -q 'maxOf(seen, n)' android/app/src/main/java/com/you/life360monitor/Crypto.kt"
ck "wakelock no timeout"   "grep -q 'wake?.acquire()' android/app/src/main/java/com/you/life360monitor/RelayService.kt"
ck "viewer cannot control" "grep -q 'if (!canControl) return' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "webview order"         "[ \"\$(grep -n 'RelayService.webView === web' android/app/src/main/java/com/you/life360monitor/MainActivity.kt | cut -d: -f1)\" -lt \"\$(grep -n '^    web = null' android/app/src/main/java/com/you/life360monitor/MainActivity.kt | cut -d: -f1)\" ]"
ck "shell syntax"          "for s in *.sh; do bash -n \"\$s\" || exit 1; done"
ck "node syntax"           "node --check server/server.js"
if command -v swiftc >/dev/null 2>&1; then
  ck "swift parses"        "for s in iphone/*.swift; do swiftc -parse \"\$s\" 2>/dev/null || exit 1; done"
fi

ck "binary frame tag" "grep -q 'Data(\[0x01\])' iphone/Relay.swift"
ck "android tag dispatch" "grep -q '0x01.toByte()' android/app/src/main/java/com/you/life360monitor/RelayService.kt"

ck "port retry" "grep -q 'portTries' android/app/src/main/java/com/you/life360monitor/RelayService.kt"
ck "upload no cl" "grep -q 'ByteArrayOutputStream' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"

ck "server diag route" "grep -q \"app.get('/diag'\" server/server.js"
ck "server geo route" "grep -q \"app.get('/geo'\" server/server.js"
ck "hist keeps handle" "grep -q 'private static var handle' iphone/Hist.swift"

ck "outbox keeps handle" "grep -q 'private var handle' iphone/App.swift"
ck "asset normalizes" "grep -q 'ArrayDeque<String>' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "clips cached flag" "grep -q 'guard enabled, let copy' iphone/Engine.swift"

ck "node bind retry" "grep -q 'EADDRINUSE' server/server.js"
ck "outbox no hist dup" "grep -q 'sendJSON(o, log: false)' iphone/App.swift"
ck "updater active gate" "grep -q 'applicationState == .active' iphone/Updater.swift"

ck "server liveness check" "grep -q 'srv?.isAlive == true' android/app/src/main/java/com/you/life360monitor/RelayService.kt"
ck "noext keeps verify" "grep -q 'name: verify invariants' no-ext.sh"

ck "token change resets" "grep -q 'toktag' android/app/src/main/java/com/you/life360monitor/RelayService.kt"
ck "sender counter durable" "grep -q 'forKey: .ctr.' iphone/Crypto.swift"
ck "configure clears state" "grep -q 'relay-state.json' configure.sh"

ck "apk hash pinned" "grep -q 'hash mismatch' android/app/src/main/java/com/you/life360monitor/Updater.kt"
ck "apk hash published" "grep -q 'apk.sha256' .github/workflows/android.yml"

ck "relay host overridable" "grep -q 'static var host' iphone/Config.swift"
ck "host change reconnects" "grep -q 'Sock.shared.restart()' iphone/Settings.swift"

ck "clip tag in doFinal" "grep -q 'doFinal(b, 12, b.size - 12)' android/app/src/main/java/com/you/life360monitor/RelayCrypto.kt"

ck "photo is img" "grep -q '<img id=\"photo\"' server/public/index.html"

ck "clips saved to downloads" "grep -q 'Saver.save(ctx, name, plain' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"

ck "photo viewer" "grep -q 'id=\"full\"' server/public/index.html"

ck "folder bridge" "grep -q 'fun openDownloads' android/app/src/main/java/com/you/life360monitor/MainActivity.kt"

ck "device frames reach webview" "grep -q 'pushText(plain)' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"

ck "swift window boundary"    "grep -q 'seen - n >= window' iphone/Crypto.swift"
ck "kotlin window boundary"    "grep -q 'seen - n < window' android/app/src/main/java/com/you/life360monitor/Crypto.kt"
ck "relay window boundary"     "grep -q 'seen - n < window' android/app/src/main/java/com/you/life360monitor/RelayCrypto.kt"
ck "swift min frame 37"       "grep -q 'raw.count >= 37' iphone/Crypto.swift"
ck "outbox no overwrite"       "grep -q 'fileExists(atPath: self.url.path)' iphone/App.swift"
ck "hist no overwrite"         "grep -q 'fileExists(atPath: Self.file.path)' iphone/Hist.swift"
ck "keyboard requeue on fail"  "grep -q 'pending.insert(contentsOf: lines' iphone/Keyboard.swift"
ck "sock flush sequential"     "grep -q 'self.queue.removeFirst()' iphone/Sock.swift"
ck "export vars global"        "grep -q 'var exportT = null, exportSettle = null' server/public/index.html"
ck "reload backoff persists"    "grep -q 'sessionStorage' server/public/index.html"
ck "snap defer domready"        "grep -q 'DOMContentLoaded' server/public/index.html"
ck "android stores photo"       "grep -q 'photo = o.optString' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "android stores gps"         "grep -q 'gps = o' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "android snapshot photo"     "grep -q 'photo?.let' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "android settings split"     "grep -q 'if (v is Boolean) bools.put' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "android sweep filters clips" "grep -q 'clips.removeAll' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "android deviceReady open"   "grep -q 'd.isOpen' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "android no-device note"     "grep -q 'no device connected' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "settings vlock"             "grep -q 'vlock.lock()' iphone/Settings.swift"

ck "clip head appended"          "grep -q 'row.appendChild(head)' server/public/index.html"
ck "export single timeout"       "! grep -q 'setTimeout(writeExport, 2500)' server/public/index.html"
ck "export cancel previous"      "grep -q 'clearTimeout(exportT); clearTimeout(exportSettle)' server/public/index.html"
ck "outbox flush resets handle"  "grep -q 'self.handle = nil' iphone/App.swift"
ck "outbox append fallback"      "grep -q 'h.seekToEndOfFile()' iphone/App.swift"
ck "hist append fallback"        "grep -q 'h.seekToEndOfFile()' iphone/Hist.swift"
ck "camera flip toggles"         "grep -q '.front ? .back : .front' iphone/Relay.swift"
ck "webview debug enabled"     "grep -q 'setWebContentsDebuggingEnabled(true)' android/app/src/main/java/com/you/life360monitor/MainActivity.kt"
ck "sock ready flag"             "grep -q 'private var ready' iphone/Sock.swift"
ck "sock onMessage"              "grep -q 'onMessage' iphone/Sock.swift"
ck "sock send via queue only"  "grep -q 'self.queue.append(b64)' iphone/Sock.swift"
ck "relay dedup cmd"             "grep -q 'lastCmd' iphone/Relay.swift"
ck "relay sock handler"          "grep -q 'Sock.shared.onMessage' iphone/Relay.swift"
ck "android sendText returns"    "grep -q 'fun sendText(s: String): Boolean' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "android sendToDevice checks open" "grep -q '!d.isOpen' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "android ping loop"           "grep -q 'OpCode.Ping' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "android alive map"           "grep -q 'alive\[' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "android onPong marks alive"  "grep -q 'alive\[this\] = true' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "mqtt ready locked"           "grep -q 'rlock' iphone/Mqtt.swift"

ck "sock flush resets ready"    "grep -q 'self.ready = false' iphone/Sock.swift"
ck "sock send via queue"        "grep -q 'self.queue.append(b64)' iphone/Sock.swift"
ck "sock stale task guard"      "grep -q 'self.task === t else { return }' iphone/Sock.swift"
ck "relay prefers sock"         "grep -q 'Sock.shared.isUp { Sock.shared.send' iphone/Relay.swift"
ck "relay pcm single transport" "grep -q 'Sock.shared.isUp { self.sendSockOnly' iphone/Relay.swift"
ck "outbox guards transport"    "grep -q 'Sock.shared.isUp || Mqtt.shared.isReady else { return }' iphone/App.swift"
ck "snapshot restores clips"    "grep -q 'm.clips' server/public/index.html"
ck "snapshot restores gps"      "grep -q 'm.gps || m.loc' server/public/index.html"
ck "addclip preserves metadata" "grep -q 'm.at || Date.now()' server/public/index.html"
ck "addclip keeps seconds"      "grep -q 'm.seconds || 0' server/public/index.html"
ck "android shutdown stops ping" "grep -q 'fun shutdown()' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "android ping removes closed" "grep -q 'alive.remove(c); continue' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "android health open"        "grep -q 'dOpen' android/app/src/main/java/com/you/life360monitor/RelayServer.kt"
ck "alert detail no random photo" "grep -q 'shot.b64' server/public/index.html"

ck "snapshot normalizes clips"   "grep -q 'c.at || c.t' server/public/index.html"
ck "snapshot dedups clips"       "grep -q 'seen\[norm.name\]' server/public/index.html"
ck "snapshot does not replace"   "! grep -q 'state.clips = m.clips' server/public/index.html"
ck "sock guards onMessage"       "grep -q 'self.task === t, case .string' iphone/Sock.swift"
ck "sock guards failure"         "grep -q 'guard self.task === t else { return }' iphone/Sock.swift"
ck "sock guards ping"            "grep -q 'guard self.task === t else { return }; self.ready' iphone/Sock.swift"
ck "sock resets connecting on url fail" "grep -q 'connecting = false; return }' iphone/Sock.swift"
ck "outbox mqtt keeps records"   "grep -q 'Sock.shared.isUp {' iphone/App.swift"
ck "outbox socket clears file"   "grep -q '\"\".write(to: self.url' iphone/App.swift"

echo
[ "$fail" -eq 0 ] && echo "ALL GOOD" || echo "SOMETHING FAILED"
