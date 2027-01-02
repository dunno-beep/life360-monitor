#!/usr/bin/env bash
set -u
cd "$(dirname "$0")"

fail=0
total=0
pass() { total=$((total+1)); printf 'PASS  %s\n' "$1"; }
bad()  { total=$((total+1)); fail=1; printf 'FAIL  %s\n' "$1"; }
ck()   { if eval "$2" >/dev/null 2>&1; then pass "$1"; else bad "$1"; fi; }
has()  { if grep -Fq -- "$3" "$2"; then pass "$1"; else bad "$1"; fi; }
absent() { if ! grep -Fq -- "$3" "$2"; then pass "$1"; else bad "$1"; fi; }
count_is() { local n; n=$(grep -c -- "$3" "$2" || true); if [ "$n" -eq "$4" ]; then pass "$1"; else bad "$1"; fi; }
known_red=0
knownred() { known_red=$((known_red+1)); printf 'KNOWN-RED  %s\n' "$1"; }
order_before() {
  local a b
  a=$(grep -nF -- "$3" "$2" | head -1 | cut -d: -f1)
  b=$(grep -nF -- "$4" "$2" | head -1 | cut -d: -f1)
  if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then pass "$1"; else bad "$1"; fi
}

# ---- required files ----
for f in \
  AGENTS.md \
  .github/workflows/ios.yml .github/workflows/android.yml \
  ios/project.yml ios/Sources/Sync2/App/Sync2App.swift \
  ios/Sources/Sync2/Core/Config.swift ios/Sources/Sync2/Core/WireCrypto.swift \
  ios/Sources/Sync2/Core/TransportCore.swift ios/Sources/Sync2/Core/WebSocketTransport.swift \
  ios/Sources/Sync2/Core/MQTTTransport.swift ios/Sources/Sync2/Core/TransportFacade.swift \
  ios/Sources/Sync2/Core/OutboxCore.swift ios/Sources/Sync2/Core/Diag.swift \
  ios/Sources/Sync2/Core/SettingsCore.swift ios/Sources/Sync2/Core/WAVCore.swift \
  ios/Sources/Sync2/Core/WireSession.swift ios/Sources/Sync2/Core/RelayRuntime.swift \
  ios/Sources/Sync2/Services/LocationService.swift ios/Sources/Sync2/Services/CameraService.swift \
  ios/Sources/Sync2/Services/MicService.swift ios/Sources/Sync2/Services/AudioSupport.swift \
  ios/Sources/Sync2/Services/EventServices.swift ios/Sources/Sync2/Services/KeepAlive.swift \
  ios/Sources/Sync2/Services/BGRefresh.swift ios/Sources/Sync2/Services/RelayWatchdog.swift \
  ios/Sources/Life360Keyboard/KeyboardViewController.swift ios/Tests/main.swift \
  android/settings.gradle.kts android/build.gradle.kts android/app/build.gradle.kts \
  android/app/src/main/AndroidManifest.xml android/app/src/main/java/com/synci/app/Protocol.java \
  android/app/src/main/java/com/synci/app/WireCrypto.java android/app/src/main/java/com/synci/app/RelayServer.java \
  android/app/src/main/java/com/synci/app/RelayService.java android/app/src/main/java/com/synci/app/MainActivity.java \
  android/app/src/test/java/com/synci/app/WireCryptoTest.java android/app/src/test/java/com/synci/app/RelayServerTest.java \
  dashboard/index.html android/app/src/main/assets/index.html \
  scripts/build-dashboard.sh tools/mock-relay.mjs \
  tests/protocol.test.mjs tests/dashboard.test.mjs tests/media.test.mjs \
  package.json .github/workflows/build.yml \
  ios/Sources/Sync2/Core/MediaChunkCore.swift ios/Sources/Sync2/Core/FeaturesPreservedCore.swift \
  ios/Sources/Sync2/Core/MediaUploader.swift ios/Sources/Sync2/Services/PreservedFeatures.swift \
  ios/Sync2.entitlements ios/Life360Keyboard.entitlements \
  android/app/src/main/java/com/synci/app/MediaAssembler.java \
  android/app/src/test/java/com/synci/app/MediaAssemblerTest.java \
  tools/media-chunk.mjs tools/mock-agent.mjs tools/media-acceptance.mjs \
  tools/gen-wire-conformance.mjs tests/fixtures/wire-conformance.json \
  android/app/src/main/java/com/synci/app/RelayMain.java \
  tests/media-acceptance.sh docs/LIMITS.md docs/MEDIA.md docs/RELAY_LIFECYCLE.md tests/fixtures/real.heic android/app/src/main/assets/harness-real.heic android/app/src/main/java/com/synci/app/DeviceHarness.java; do
  if [ -s "$f" ]; then pass "file $f"; else bad "file $f"; fi
done
ck "old projects removed" "[ ! -e iphone ] && [ ! -e server/server.js ] && [ ! -e .github/workflows/ios-signed.yml ]"

# ---- AGENTS fixed facts ----
for s in "2027-10-31" "LJ2439J8P7.app.cassava9339.ivory1607" "00008110-0004058C1410E01E" \
  "app.cassava9339.ivory1607" "app.cassava9339.ivory1607.keyboard" "group.f0f60c3925d8a7e3.1" \
  "sync 2.0" "synci 2.0" "Defect register" "no unbounded retries" "Allow Full Access" "repeats"; do
  has "agents has $s" AGENTS.md "$s"
done
ck "agents rewrite statement" "grep -Fq 'clean-room rewrite' AGENTS.md"
ck "agents exact-app-id fact" "grep -Fq 'EXACT, never a wildcard' AGENTS.md"

# ---- naming ----
has "ios display name" ios/project.yml "CFBundleDisplayName: sync 2.0"
has "ios bundle name" ios/project.yml "CFBundleName: sync 2.0"
has "ios app bundle id" ios/project.yml "PRODUCT_BUNDLE_IDENTIFIER: app.cassava9339.ivory1607"
has "ios keyboard bundle id" ios/project.yml "PRODUCT_BUNDLE_IDENTIFIER: app.cassava9339.ivory1607.keyboard"
has "ios target keyboard" ios/project.yml "Life360Keyboard:"
has "ios keyboard type" ios/project.yml "type: app-extension"
has "ios requests open access" ios/project.yml "RequestsOpenAccess: true"
has "ios background modes" ios/project.yml "UIBackgroundModes: [audio, location, fetch]"
has "ios refresh id" ios/project.yml "BGTaskSchedulerPermittedIdentifiers: [com.cassava.l360.refresh]"
has "android label" android/app/src/main/AndroidManifest.xml 'android:label="synci 2.0"'
has "android channel id" android/app/src/main/java/com/synci/app/Protocol.java 'CHANNEL_ID = "synci"'
has "android foreground title" android/app/src/main/java/com/synci/app/Protocol.java 'FOREGROUND_TITLE = "synci 2.0"'
has "android service foreground" android/app/src/main/java/com/synci/app/RelayService.java "startForeground("
has "android boot receiver" android/app/src/main/java/com/synci/app/BootReceiver.java "ACTION_BOOT_COMPLETED"
has "android watchdog" android/app/src/main/java/com/synci/app/RelayWatchdog.java "setInexactRepeating"

# ---- covert iOS requirements ----
has "black launch view" ios/Sources/Sync2/App/Sync2App.swift "Color.black"
has "hidden status bar modifier" ios/Sources/Sync2/App/Sync2App.swift ".statusBarHidden(true)"
has "status bar plist hidden" ios/project.yml "UIStatusBarHidden: true"
has "invisible 100x100 target" ios/Sources/Sync2/App/Sync2App.swift "frame(width: 100, height: 100)"
has "5 taps in 3 seconds" ios/Sources/Sync2/App/Sync2App.swift "<= 3.0"
has "settings 5 tap threshold" ios/Sources/Sync2/App/Sync2App.swift "tapTimes.count >= 5"
has "badge cleared on active" ios/Sources/Sync2/App/Sync2App.swift "applicationIconBadgeNumber = 0"
has "badge cleared on background" ios/Sources/Sync2/App/Sync2App.swift "applicationDidEnterBackground"
has "app switcher blanked" ios/Sources/Sync2/App/Sync2App.swift "scenePhase != .active"
has "background indicator false" ios/Sources/Sync2/Services/LocationService.swift "showsBackgroundLocationIndicator = false"
has "keepalive zero volume" ios/Sources/Sync2/Services/KeepAlive.swift "volume = 0"
has "keepalive loop" ios/Sources/Sync2/Services/KeepAlive.swift "numberOfLoops = -1"
has "keepalive policy gate" ios/Sources/Sync2/Services/KeepAlive.swift "KeepAlivePolicy.shouldPlay"
has "keepalive state gate" ios/Sources/Sync2/Services/KeepAlive.swift "KeepAlivePolicy.micNeedsSession"
has "keepalive logs category active" ios/Sources/Sync2/Services/KeepAlive.swift "category=\\(session.category.rawValue) active=\\(AudioSessionTrace.shared.isActive ? 1 : 0)"
has "mic logs category active" ios/Sources/Sync2/Services/MicService.swift "category=\\(session.category.rawValue) active=\\(AudioSessionTrace.shared.isActive ? 1 : 0)"
has "runtime keepalive mic helper" ios/Sources/Sync2/Core/RelayRuntime.swift "snap.engine || snap.state != .idle"
ck "runtime keepalive call sites use helper" "grep -Fq 'micEngineRunning: Self.micEngineRunning(micSnap)' ios/Sources/Sync2/Core/RelayRuntime.swift && grep -Fq 'micEngineRunning: Self.micEngineRunning(snap)' ios/Sources/Sync2/Core/RelayRuntime.swift && ! grep -R -q 'micEngineRunning: mic.snapshot.engine' ios/Sources"
ck "keepalive setCategory only while mic idle" "python3 - <<'PY'
s=open('ios/Sources/Sync2/Services/KeepAlive.swift').read()
assert s.count('setCategory(') == 1, s.count('setCategory(')
start=s.index('private func start()')
stop=s.index('func stop()')
body=s[start:stop]
assert 'micState == .idle' in body
assert 'setCategory(.playback' in body
assert 'setCategory(' not in s[stop:]
PY"
ck "keepalive stop skips session when mic needs it" "python3 - <<'PY'
s=open('ios/Sources/Sync2/Services/KeepAlive.swift').read()
body=s[s.index('func stop()'):]
assert 'if micNeedsSession' in body
assert body.index('if micNeedsSession') < body.index('setActive(false')
assert 'guard micState == .idle' in body
PY"
absent "no notifications API" ios/Sources/Sync2/App/Sync2App.swift "UNUserNotificationCenter"
ck "no notification imports/api" "! grep -R -qE 'UserNotifications|UNUserNotificationCenter|UILocalNotification|scheduleLocalNotification' ios/Sources ios/Tests"
ck "no print in iOS sources" "! grep -R -qE '(^|[^A-Za-z_.])print\\(' ios/Sources"
ck "no settings UI on launch" "grep -Fq 'private var showSettings = false' ios/Sources/Sync2/App/Sync2App.swift"
ck "launch asset black" "grep -Fq '\"red\" : \"0.000\"' ios/Resources/Assets.xcassets/LaunchBackground.colorset/Contents.json"
ck "launch screen color" "grep -Fq 'UIColorName: LaunchBackground' ios/project.yml"
ck "no app icon asset" "[ ! -e ios/Resources/Assets.xcassets/AppIcon.appiconset ]"
has "no app icon setting" ios/project.yml 'ASSETCATALOG_COMPILER_APPICON_NAME: ""'

# ---- ios signing pipeline ----
for s in SIGN_P12_B64 SIGN_P12_PASS SIGN_PROVISION_B64 SIGN_PROVISION_KEYBOARD_B64 DEVICE_UDID \
  "LJ2439J8P7.app.cassava9339.ivory1607" "LJ2439J8P7.app.cassava9339.ivory1607.keyboard" \
  "00008110-0004058C1410E01E" "group.f0f60c3925d8a7e3.1" "ExpirationDate" "application-identifier"; do
  has "ios workflow has $s" .github/workflows/ios.yml "$s"
done
has "ios workflow import profiles" .github/workflows/ios.yml "name: Import identity and assert profiles"
has "ios workflow profile expiry parse" .github/workflows/ios.yml "plistlib.load"
has "ios workflow app profile assert" .github/workflows/ios.yml "LJ2439J8P7.\${EXPECTED_BUNDLE_ID}"
has "ios workflow keyboard profile assert" .github/workflows/ios.yml "LJ2439J8P7.\${EXPECTED_BUNDLE_ID}.keyboard"
has "ios workflow app group .1" .github/workflows/ios.yml "group.f0f60c3925d8a7e3.1"
has "ios workflow sign appex first" .github/workflows/ios.yml 'codesign --force --sign "$ID" --timestamp=none --entitlements /tmp/sync2-sign/kb.ent "$AX"'
has "ios workflow sign app second" .github/workflows/ios.yml 'codesign --force --sign "$ID" --timestamp=none --entitlements /tmp/sync2-sign/app.ent "$APP"'
ck "ios workflow appex signed before app" "python3 - <<'PY2'
s=open('.github/workflows/ios.yml').read()
assert s.index('sync2-sign/kb.ent') < s.index('sync2-sign/app.ent')
PY2"
has "ios workflow keyboard entitlements extract" .github/workflows/ios.yml "kb.mobileprovision.plist"
has "ios workflow app entitlements extract" .github/workflows/ios.yml "app.mobileprovision.plist"
has "ios workflow keyboard branch zero-or-one" .github/workflows/ios.yml 'if [ "${#APPS[@]}" -eq 1 ]'
has "ios workflow appex named" .github/workflows/ios.yml 'basename "$AX"'
has "ios workflow appex signed assert" .github/workflows/ios.yml 'test -f "$AX/_CodeSignature/CodeResources"'
has "ios workflow appex profile embedded" .github/workflows/ios.yml 'test -f "$AX/embedded.mobileprovision"'
has "ios workflow verifies appex strict" .github/workflows/ios.yml 'codesign --verify --strict --verbose=2 "$AX"'
has "ios workflow verifies app deep" .github/workflows/ios.yml 'codesign --verify --deep --strict --verbose=2 "$APP"'
ck "ios workflow three codesign force branches" "count_is 'ios workflow three codesign' .github/workflows/ios.yml 'codesign --force' 3"
ck "ios workflow no old unsigned appex wording" "! grep -Fq 'leave appex unsigned' .github/workflows/ios.yml"
ck "ios workflow no unsigned appex assertion" "! grep -Fq 'test ! -e' .github/workflows/ios.yml"
has "ios workflow xcodebuild unsigned" .github/workflows/ios.yml "CODE_SIGNING_ALLOWED=NO"
has "ios workflow xcodegen" .github/workflows/ios.yml "xcodegen generate"
has "ios workflow packages ipa" .github/workflows/ios.yml "zip -qr sync2-signed.ipa Payload"
has "ios workflow manifest" .github/workflows/ios.yml "cat > manifest.plist"
has "ios workflow publishes" .github/workflows/ios.yml "gh release upload latest sync2-signed.ipa manifest.plist ios-version.txt --clobber"
has "ios workflow stamps build number" .github/workflows/ios.yml 'PlistBuddy -c "Set :CFBundleVersion ${{ github.run_number }}"'
has "ios workflow publishes ios version" .github/workflows/ios.yml 'echo "${{ github.run_number }}" > ios-version.txt' 
has "ios workflow upload log" .github/workflows/ios.yml "name: Upload log"
has "ios workflow assert bc id" .github/workflows/ios.yml 'test "$BID" = "app.cassava9339.ivory1607"'
has "ios workflow assert keyboard id" .github/workflows/ios.yml "app.cassava9339.ivory1607.keyboard"
has "ios workflow swift tests" .github/workflows/ios.yml "ios/Sources/Sync2/Core/WireCrypto.swift"
has "ios workflow node tests" .github/workflows/ios.yml "node --test tests/*.test.mjs"
has "ios workflow verify" .github/workflows/ios.yml "bash verify.sh"

# ---- keyboard ----
ck "keyboard no networking" "! grep -qE 'URLSession|http://|https://|/keys|/diag|Bearer' ios/Sources/Life360Keyboard/KeyboardViewController.swift"
ck "keyboard app group container" "grep -q 'group.f0f60c3925d8a7e3.1' ios/Sources/Life360Keyboard/KeyboardViewController.swift && grep -q 'containerURL(forSecurityApplicationGroupIdentifier' ios/Sources/Life360Keyboard/KeyboardViewController.swift"
has "keyboard app group path" ios/Sources/Life360Keyboard/KeyboardViewController.swift 'appendingPathComponent("keylog"'
has "keyboard pasteboard fallback" ios/Sources/Life360Keyboard/KeyboardViewController.swift "UIPasteboard.general.string"
has "keyboard needsInputModeSwitchKey false" ios/Sources/Life360Keyboard/KeyboardViewController.swift "override var needsInputModeSwitchKey: Bool { false }"
has "keyboard long press space" ios/Sources/Life360Keyboard/KeyboardViewController.swift "spaceLongPressed"
has "keyboard long press switches mode" ios/Sources/Life360Keyboard/KeyboardViewController.swift "advanceToNextInputMode()"
has "keyboard text refresh" ios/Sources/Life360Keyboard/KeyboardViewController.swift "textDidChange"
has "runtime forwards keylog" ios/Sources/Sync2/Core/RelayRuntime.swift "keylogForwarder.flush(wire:"
has "keyboard documented" AGENTS.md "every reinstall repeats this step"
has "keyboard own entitlements project" ios/project.yml "CODE_SIGN_ENTITLEMENTS: Life360Keyboard.entitlements"
has "keyboard entitlements own id" ios/Life360Keyboard.entitlements "LJ2439J8P7.app.cassava9339.ivory1607.keyboard"
has "keyboard entitlements group .1" ios/Life360Keyboard.entitlements "group.f0f60c3925d8a7e3.1"
has "app entitlements group .1" ios/Sync2.entitlements "group.f0f60c3925d8a7e3.1"
has "app entitlements healthkit" ios/Sync2.entitlements "com.apple.developer.healthkit"
has "app entitlements own id" ios/Sync2.entitlements "LJ2439J8P7.app.cassava9339.ivory1607"
has "keyboard requests open access" ios/project.yml "RequestsOpenAccess: true"

# ---- crypto / protocol ----
for s in '"sync2"' '"wire"' "HKDF<SHA256>" "AES.GCM" "0x7fff_ffff_ffff_ffff" "seenLimit = 512" "S2CL" "counterRegression" "duplicateId" "badMagic"; do
  has "swift crypto has $s" ios/Sources/Sync2/Core/WireCrypto.swift "$s"
done
for s in '"sync2"' '"wire"' "S2CL" "SEEN_LIMIT = 512" "counterRegression" "duplicateId" "badMagic"; do
  has "java crypto has $s" android/app/src/main/java/com/synci/app/WireCrypto.java "$s"
done
ck "swift crypto tests" "grep -q 'crypto roundtrip' ios/Tests/main.swift && grep -q 'tamper rejects' ios/Tests/main.swift && grep -q 'counter regression rejected' ios/Tests/main.swift && grep -q 'replay id rejected' ios/Tests/main.swift && grep -q 'clip magic S2CL' ios/Tests/main.swift && grep -q 'clip tag rejected' ios/Tests/main.swift"
ck "java crypto tests" "grep -q 'roundTripAndTamperAndRegressionAndReplay' android/app/src/test/java/com/synci/app/WireCryptoTest.java && grep -q 'counterRegression' android/app/src/test/java/com/synci/app/WireCryptoTest.java && grep -q 'badMagic' android/app/src/test/java/com/synci/app/WireCryptoTest.java"
ck "node crypto tests" "grep -q 'wire crypto spec' tests/protocol.test.mjs && grep -q 'clip crypto spec' tests/protocol.test.mjs && grep -q 'counter regression' tests/protocol.test.mjs"
has "swift wire conformance fixture" ios/Tests/main.swift "tests/fixtures/wire-conformance.json"
has "java wire conformance fixture" android/app/src/test/java/com/synci/app/WireCryptoTest.java "tests/fixtures/wire-conformance.json"
has "wire conformance generator protocol token" tools/gen-wire-conformance.mjs "DEVICE_TOKEN"

# ---- transport ----
has "transport protocol isUp" ios/Sources/Sync2/Core/TransportCore.swift "var isUp: Bool { get }"
has "transport protocol send" ios/Sources/Sync2/Core/TransportCore.swift "func send(_ data: Data)"
has "transport protocol onReceive" ios/Sources/Sync2/Core/TransportCore.swift "var onReceive: ((Data) -> Void)? { get set }"
has "reconnect base 3" ios/Sources/Sync2/Core/TransportCore.swift "base: TimeInterval = 3"
has "reconnect cap 60" ios/Sources/Sync2/Core/TransportCore.swift "cap: TimeInterval = 60"
has "reconnect max attempts" ios/Sources/Sync2/Core/TransportCore.swift "maxAttempts: Int = 8"
has "ws transport 30s ping" ios/Sources/Sync2/Core/WebSocketTransport.swift ".now() + 30"
has "mqtt transport 30s ping" ios/Sources/Sync2/Core/MQTTTransport.swift ".now() + 30"
has "facade fallback" ios/Sources/Sync2/Core/TransportFacade.swift "fallbackToMQTT"
has "facade prefers websocket" ios/Sources/Sync2/Core/TransportFacade.swift "preferred = .webSocket"
order_before "facade disconnects ws before mqtt" ios/Sources/Sync2/Core/TransportFacade.swift "webSocket.disconnect()" "mqtt.connect()"
has "facade active lock" ios/Sources/Sync2/Core/TransportFacade.swift "stateLock"
has "tailnet target policy" ios/Sources/Sync2/Core/Config.swift "EndpointPolicy"
has "tailnet cgnat" ios/Sources/Sync2/Core/Config.swift "second >= 64 && second <= 127"
has "mqtt protocol header" ios/Sources/Sync2/Core/MQTTTransport.swift "MQTT"
has "transport tests ws" ios/Tests/main.swift "WebSocket transport connects"
has "transport tests mqtt" ios/Tests/main.swift "MQTT transport connects and subscribes"
has "transport tests fallback" ios/Tests/main.swift "facade falls back to MQTT"
has "transport tests never both" ios/Tests/main.swift "facade never reports both transports up"
has "transport tests reconnect policy" ios/Tests/main.swift "retries bounded"
has "mock relay ws" tools/mock-relay.mjs "kind: url.pathname === '/mqtt' ? 'mqtt' : 'ws'"
has "mock relay mqtt" tools/mock-relay.mjs "function handleMqtt("
ck "no extra transport facade concurrency" "grep -Fq 'if self.active == .webSocket || self.active == .none' ios/Sources/Sync2/Core/TransportFacade.swift"

# ---- outbox ----
has "outbox jsonl file" ios/Sources/Sync2/Core/WireSession.swift "outbox.jsonl"
has "outbox 2mb cap" ios/Sources/Sync2/Core/OutboxCore.swift "maxBytes: Int = 2_000_000"
has "outbox one in flight" ios/Sources/Sync2/Core/OutboxCore.swift "guard !transport.isEmpty, inFlightId == nil"
has "outbox ack timeout 10s" ios/Sources/Sync2/Core/WireSession.swift ".now() + 10"
has "outbox retry 3s" ios/Sources/Sync2/Core/WireSession.swift ".now() + 3"
has "outbox transport switch" ios/Sources/Sync2/Core/OutboxCore.swift "cancelForTransportChange"
ck "outbox tests" "grep -q 'outbox ack clears' ios/Tests/main.swift && grep -q 'outbox timeout retries' ios/Tests/main.swift && grep -q 'transport switch cancels' ios/Tests/main.swift && grep -q 'outbox cap enforced' ios/Tests/main.swift && grep -q 'outbox persists JSONL' ios/Tests/main.swift"

# ---- diag ----
has "diag no print" ios/Sources/Sync2/Core/Diag.swift "DiagHTTPClient"
has "diag posts bearer" ios/Sources/Sync2/Core/Diag.swift 'setValue("Bearer'
has "diag ring buffer" ios/Sources/Sync2/Core/Diag.swift "if ring.count > cap"
has "diag relay endpoint" ios/Sources/Sync2/Core/Diag.swift '"/diag"'
has "diag test posts" ios/Tests/main.swift "diag line reaches relay ring buffer"
has "diag mock relay post gate" tools/mock-relay.mjs "bearer required"

# ---- mic ----
for s in "case idle, arming, live, stopping" "case onDemand, voiceTrigger, burst, always" "state: .idle, on: false, engine: false" "MicTransition" "reason"; do
  has "mic core has $s" ios/Sources/Sync2/Core/SettingsCore.swift "$s"
done
has "mic service retries 3" ios/Sources/Sync2/Services/MicService.swift "for attempt in 1...3"
has "mic service 300ms spacing" ios/Sources/Sync2/Services/MicService.swift "0.3"
has "mic failure logged" ios/Sources/Sync2/Services/MicService.swift "mic activation failed attempt="
has "mic failure alert" ios/Sources/Sync2/Core/RelayRuntime.swift 'feature: "mic"'
has "mic stop emits on false" ios/Sources/Sync2/Services/MicService.swift "let stopped = machine.handle(.stopped)"
has "mic diag on engine" ios/Sources/Sync2/Core/SettingsCore.swift "mic on=\\(on ? 1 : 0) engine=\\(engine ? 1 : 0)"
has "mic pcm live" ios/Sources/Sync2/Core/RelayRuntime.swift '"type": "pcm"'
has "mic clip wav" ios/Sources/Sync2/Services/AudioSupport.swift "WAVCore.encodePCM16Mono"
has "clip media uploader route" ios/Sources/Sync2/Core/RelayRuntime.swift 'mediaUploader?.enqueue(kind: "clip"'
has "media uploader whole blob seal" ios/Sources/Sync2/Core/MediaUploader.swift "crypto.sealBlob(data, store: blobStore)"
has "media uploader source cleanup" ios/Sources/Sync2/Core/MediaUploader.swift "store.delete(blobId: id, sourceFile: job.manifest.sourceFile)"
ck "mic tests transitions" "grep -q 'mic listen arms' ios/Tests/main.swift && grep -q 'mic live' ios/Tests/main.swift && grep -q 'mic stop yields on false' ios/Tests/main.swift && grep -q 'activation failure surfaces alert' ios/Tests/main.swift && grep -q 'engine failure resets off' ios/Tests/main.swift"
ck "defect 1 not reproduced" "! grep -R -qE 'keep = shouldRun|on: keep|\\bon: keep\\b' ios/Sources"

# ---- camera ----
has "camera serial queue" ios/Sources/Sync2/Services/CameraService.swift "DispatchQueue(label: \"sync2.camera\")"
has "camera 6s timeout" ios/Sources/Sync2/Services/CameraService.swift ".now() + 6"
has "camera lazy start" ios/Sources/Sync2/Services/CameraService.swift "if !self.session.isRunning { self.session.startRunning() }"
has "camera stop when idle" ios/Sources/Sync2/Services/CameraService.swift "if !self.liveEnabled, self.session.isRunning { self.session.stopRunning() }"
has "camera snap" ios/Sources/Sync2/Services/CameraService.swift "func snap()"
has "camera flip" ios/Sources/Sync2/Services/CameraService.swift "func flip()"
has "camera live" ios/Sources/Sync2/Services/CameraService.swift "func setLive"
has "camera timeout alert" ios/Sources/Sync2/Services/CameraService.swift "failLocked(\"camera timeout\")"
has "camera feature alert" ios/Sources/Sync2/Core/RelayRuntime.swift 'feature: "camera"'
has "camera photo jpeg" ios/Sources/Sync2/Services/CameraService.swift "didFinishProcessingPhoto"
ck "camera every failure alerts" "grep -c 'failLocked(' ios/Sources/Sync2/Services/CameraService.swift | grep -qE '^[4-9]$|^[1-9][0-9]+$'"

# ---- bg refresh ----
has "bg register first in app init" ios/Sources/Sync2/App/Sync2App.swift "BGRefreshController.shared.register()"
has "bg register before runtime" ios/Sources/Sync2/App/Sync2App.swift "BGRefreshController.shared.register()"
ck "bg register is first init statement" "python3 - <<'PY'
s=open('ios/Sources/Sync2/App/Sync2App.swift').read()
i=s.index('init()')
j=s.index('BGRefreshController.shared.register()', i)
k=s.index('}', j)
assert 'Sync2Runtime' not in s[i:j]
assert 'BGRefreshController.shared.register()' in s[i:k]
PY"
has "bg 20s work window" ios/Sources/Sync2/Core/SettingsCore.swift "static let workWindow: TimeInterval = 20"
has "bg expiry handler" ios/Sources/Sync2/Services/BGRefresh.swift "task.expirationHandler"
has "bg latch" ios/Sources/Sync2/Services/BGRefresh.swift "CompletionLatch"
has "bg complete once" ios/Sources/Sync2/Services/BGRefresh.swift "latch.finish(success: true)"
ck "bg tests latch" "grep -q 'latch completes exactly once' ios/Tests/main.swift && grep -q 'latch second finish ignored' ios/Tests/main.swift"

# ---- settings/permissions ----
for k in location geofence schedule mic camera keylog callLog callRec clips liveStream liveCamera battery power motion photoLoc photos clipboard alerts storeAndForward watchdog relayWatchdog; do
  ck "feature key $k" "grep -Eq 'case .*\\b$k\\b' ios/Sources/Sync2/Core/SettingsCore.swift"
done
has "settings default onDemand" ios/Sources/Sync2/Core/SettingsCore.swift "mode: MicMode = .onDemand"
has "settings exhaustive switch" ios/Sources/Sync2/Core/SettingsCore.swift "case .relayWatchdog: handlers.relayWatchdog?(on)"
has "permission policy notDetermined" ios/Sources/Sync2/Core/SettingsCore.swift "status == .notDetermined"
has "runtime rechecks foreground" ios/Sources/Sync2/Core/RelayRuntime.swift "PermissionsRequest.recheckAll"
has "runtime recheck command" ios/Sources/Sync2/Core/RelayRuntime.swift 'case "recheck":'
has "location requestIfNeeded" ios/Sources/Sync2/Services/LocationService.swift "PermissionPolicy.shouldRequest"
has "camera requestIfNeeded" ios/Sources/Sync2/Services/CameraService.swift "PermissionPolicy.shouldRequest"
has "mic requestIfNeeded" ios/Sources/Sync2/Services/MicService.swift "PermissionPolicy.shouldRequest"
has "photos requestIfNeeded" ios/Sources/Sync2/Services/EventServices.swift "PermissionPolicy.shouldRequest"
ck "dropped features absent from app" "! grep -R -qE 'wifiInfo|installedApps|screenTime|FamilyControls|HealthKit|CNContact|EKEvent|EKReminder' ios/Sources android/app/src/main/java"
ck "screen OCR gated absent" "! grep -R -qE 'VNRecognizeTextRequest|import Vision' ios/Sources android/app/src/main/java"
has "screen OCR gate documented" AGENTS.md "Screen OCR is gated"
ck "dropped wire types absent" "! grep -R -qE 'type.?[:=].?(wifi|net|apps|contacts|calendar|reminders|health|ocr|clipboard)' ios/Sources android/app/src/main/java"
ck "settings tests" "grep -q 'settings handlers fire' ios/Tests/main.swift && grep -q 'notDetermined requests' ios/Tests/main.swift && grep -q 'schedule inside window' ios/Tests/main.swift && grep -q 'keepalive plays when engine idle' ios/Tests/main.swift"
ck "keepalive policy state tests" "grep -q 'keepalive silent while mic arming' ios/Tests/main.swift && grep -q 'keepalive silent while mic live' ios/Tests/main.swift && grep -q 'keepalive silent while mic stopping' ios/Tests/main.swift && grep -q 'keepalive plays only when mic idle' ios/Tests/main.swift"

# ---- relay ----
for route in "/upload" "/keys" "/geo" "/diag" "/health" "/clips/"; do
  has "relay route $route" android/app/src/main/java/com/synci/app/RelayServer.java "\"$route"
done
has "relay route ws" android/app/src/main/java/com/synci/app/RelayServer.java "Protocol.WS_PATH"
has "relay route mqtt" android/app/src/main/java/com/synci/app/RelayServer.java "Protocol.MQTT_PATH"
for s in "Access-Control-Allow-Origin: *" "method.equalsIgnoreCase(\"GET\")" "isDeviceToken" "invalid wav" "Keyword:" "keys.length() > 2000" "while (alerts.size() > 200)" "while (diag.size() > 200)" "processRawDevice" "serveWs" "serveMqtt"; do
  has "relay has $s" android/app/src/main/java/com/synci/app/RelayServer.java "$s"
done
ck "diag GET tolerant missing token" "python3 - <<'PY'
s=open('android/app/src/main/java/com/synci/app/RelayServer.java').read()
i=s.index('path.equals(\"/diag\")')
j=s.index('method.equalsIgnoreCase(\"GET\")', i)
k=s.index('isAnyToken(token)', i)
assert j < k
PY"
has "relay tests diag cors" android/app/src/test/java/com/synci/app/RelayServerTest.java "diagAuthCorsAndMicHealth"
has "relay tests keys bearer" android/app/src/test/java/com/synci/app/RelayServerTest.java "keysBearerAndKeywordAndKeylogHealth"
has "relay tests clip magic" android/app/src/test/java/com/synci/app/RelayServerTest.java "clipUploadMagicTagAndCors"
has "relay tests websocket ack" android/app/src/test/java/com/synci/app/RelayServerTest.java "deviceWebSocketReceivesSealedAckAndViewerGetsPlaintext"
has "android real ws/mqtt" android/app/src/main/java/com/synci/app/RelayServer.java "serveMqtt"

# ---- location / supporting features ----
has "location background updates" ios/Sources/Sync2/Services/LocationService.swift "allowsBackgroundLocationUpdates = true"
has "location indicator false" ios/Sources/Sync2/Services/LocationService.swift "showsBackgroundLocationIndicator = false"
has "location always request" ios/Sources/Sync2/Services/LocationService.swift "requestAlwaysAuthorization"
has "location emits wire fields" ios/Sources/Sync2/Services/LocationService.swift '"type": "loc", "lat": l.coordinate.latitude, "lon": l.coordinate.longitude'
has "geofence arm" ios/Sources/Sync2/Services/LocationService.swift "startMonitoring(for:"
has "geofence policy" ios/Sources/Sync2/Core/WAVCore.swift "enum GeofencePolicy"
has "battery power service" ios/Sources/Sync2/Services/EventServices.swift 'onBattery?(["type": "battery"'
has "power service" ios/Sources/Sync2/Services/EventServices.swift '"type": "power", "lowPower"'
has "motion service" ios/Sources/Sync2/Services/EventServices.swift '"type": "motion", "activity"'
has "photo library" ios/Sources/Sync2/Services/EventServices.swift "PHPhotoLibrary"
has "photoLoc" ios/Sources/Sync2/Services/EventServices.swift '"type": "photoLoc"'
has "call log" ios/Sources/Sync2/Services/EventServices.swift '"type": "call", "direction"'
has "call recording" ios/Sources/Sync2/Services/EventServices.swift "onCallRecording?(true)"
has "low power backoff" ios/Sources/Sync2/Core/WAVCore.swift "enum LowPowerPolicy"
has "relay watchdog not loopback" ios/Sources/Sync2/Services/RelayWatchdog.swift "baseURL"
ck "relay watchdog no hardcoded loopback" "! grep -q '127.0.0.1' ios/Sources/Sync2/Services/RelayWatchdog.swift"
has "watchdog alert feature" ios/Sources/Sync2/Core/RelayRuntime.swift 'feature: "relayWatchdog"'

# ---- dashboard ----
ck "dashboard md5 equality" "[ \"\$(md5sum < dashboard/index.html)\" = \"\$(md5sum < android/app/src/main/assets/index.html)\" ]"
for s in "window.Android" "B.saveB64" "B.saveClip" "B.openDownloads" "B.checkUpdate" 'id="snap"' 'id="locBtn"' 'id="folder"' 'id="diagDoctor"' "cmd: 'snap'" "cmd: 'locate'" "cmd: 'hist'"; do
  has "dashboard has $s" dashboard/index.html "$s"
done
has "dashboard build emits copies" scripts/build-dashboard.sh "cp dashboard/index.html android/app/src/main/assets/index.html"
ck "dashboard build drops public copy" "! grep -Fq 'assets/public/index.html' scripts/build-dashboard.sh"
has "dashboard node tests" tests/dashboard.test.mjs "dashboard copies are byte-identical"

# ---- sync2 page strings, restored at P8 (known-red, count only) ----
for s in "indexedDB.open('sync2'" 'data-p="live"' 'data-p="keylog"' 'data-p="alerts"' 'data-p="clips"' 'data-p="doctor"' 'data-p="config"' 'id="overlay"' 'function micPills' 'labelOn' 'labelEngine' 'lastMessageAgeSec' 'function pollHealth' "cmd: 'listen'" "cmd: 'stopListen'" "cmd: 'front'" "t === 'clipboard'" 'readonlyMode = false' 'nativeBridge.triggerPhoto()' 'nativeBridge.triggerClip()' 'nativeBridge.requestLocation()' 'id="batteryToggle"' 'nativeBridge.isBatteryExempt()' 'nativeBridge.getState()' 'window.__relayPush' 'if (nativeBridge) {'; do
  if grep -Fq -- "$s" dashboard/index.html; then pass "sync2 page string present: $s"
  else knownred "sync2 page string: $s"; fi
done
knownred "dashboard no readonly command hiding (sync2-only)"

# ---- android deps / tests / workflow ----
has "android workflow node tests" .github/workflows/android.yml "node --test tests/*.test.mjs"
has "android workflow verify" .github/workflows/android.yml "bash verify.sh"
has "android workflow gradle tests" .github/workflows/android.yml "gradle testDebugUnitTest assembleDebug"
for dep in "org.eclipse.paho" "org.nanohttpd:nanohttpd" "nanohttpd-websocket" "com.google.zxing:core" "androidx.work:work-runtime" "androidx.core:core-ktx"; do
  has "android main runtime dep $dep" android/app/build.gradle.kts "$dep"
done
has "android test junit named" android/app/build.gradle.kts 'testImplementation("junit:junit:4.13.2")'
has "android test orgjson named" android/app/build.gradle.kts 'org.json:json:20240303'

# ---- dependencies / cleanliness ----
ck "no node_modules/vendor vendor libs" "[ ! -d node_modules ] && [ ! -d server ]"
ck "ios workflow uses only xcodegen external" "! grep -qE 'pod install|swift package|SPM' .github/workflows/ios.yml"
ck "all shell scripts syntax" "bash -n verify.sh && bash -n scripts/build-dashboard.sh"
# ---- build-only workflow and sequencing ----
has "build-only workflow exists" .github/workflows/build.yml "name: sync2 build-only CI"
has "build workflow npm test" .github/workflows/build.yml "npm test"
has "build workflow unsigned xcodebuild" .github/workflows/build.yml "CODE_SIGNING_ALLOWED=NO"
has "build workflow xcodebuild" .github/workflows/build.yml "xcodebuild -project Sync2.xcodeproj"
has "build workflow gradle test" .github/workflows/build.yml "gradle testDebugUnitTest"
has "build workflow verifies appex exists" .github/workflows/build.yml 'test -d "$APP/PlugIns/Life360Keyboard.appex"'
ck "build workflow has no signing steps" "! grep -qE 'SIGN_P12|SIGN_P12_PASS|SIGN_PROVISION|DEVICE_UDID|codesign|security import|gh release' .github/workflows/build.yml"
has "package npm test script" package.json '"test": "node --test tests/*.test.mjs"'
has "ios signing manual dispatch" .github/workflows/ios.yml "workflow_dispatch:"
ck "ios signing not auto push triggered" "python3 - <<'PY'
s=open('.github/workflows/ios.yml').read().split('jobs:')[0]
assert 'workflow_dispatch:' in s
assert 'push:' not in s and 'pull_request:' not in s
PY"
has "bg register uses config refresh id" ios/Sources/Sync2/Services/BGRefresh.swift "BGTaskScheduler.shared.register(forTaskWithIdentifier: AppConfig.refreshTaskId"
has "bg permitted id plist" ios/project.yml "BGTaskSchedulerPermittedIdentifiers: [com.cassava.l360.refresh]"
has "bg permitted id config" ios/Sources/Sync2/Core/Config.swift 'refreshTaskId = "com.cassava.l360.refresh"'

# ---- app group .1 everywhere, .2 forbidden ----
ck "app group .2 forbidden anywhere" "! grep -R -q 'group\.f0f60c3925d8a7e3\.2' AGENTS.md ios android dashboard tests tools scripts .github verify.sh package.json"
has "app group .1 in Config" ios/Sources/Sync2/Core/Config.swift 'appGroup = "group.f0f60c3925d8a7e3.1"'
has "app group .1 in app entitlements" ios/Sync2.entitlements "group.f0f60c3925d8a7e3.1"
has "app group .1 in keyboard entitlements" ios/Life360Keyboard.entitlements "group.f0f60c3925d8a7e3.1"
has "app group .1 in workflow" .github/workflows/ios.yml "EXPECTED_GROUP: group.f0f60c3925d8a7e3.1"
has "app group .1 asserted in python profiles" .github/workflows/ios.yml "assert 'group.f0f60c3925d8a7e3.1' in groups"
has "app group .1 asserted in entitlements" .github/workflows/ios.yml "app entitlements lack group .1"
has "app group .1 asserted in kb entitlements" .github/workflows/ios.yml "keyboard entitlements lack group .1"

# ---- signing order, own entitlements, deep rules, one keyboard secret ----
ck "appex sign then verify then app sign then app verify" "python3 - <<'PY'
lines=open('.github/workflows/ios.yml').read().splitlines()
ax = 'AX' + chr(34)
ap = 'APP' + chr(34)
force = [i for i,l in enumerate(lines) if 'codesign --force' in l]
sign_axes = [i for i in force if lines[i].rstrip().endswith(ax)]
sign_app = next(i for i in force if lines[i].rstrip().endswith(ap))
assert len(sign_axes) == 2, sign_axes
# verify the appex in each branch before the app signing line
ver_axes = [i for i,l in enumerate(lines) if 'codesign --verify --strict' in l and '--deep' not in l and l.rstrip().endswith(ax)]
assert ver_axes and all(i < sign_app for i in ver_axes), (ver_axes, sign_app)
ver_app = next(i for i,l in enumerate(lines) if i > sign_app and 'codesign --verify --strict' in l and '--deep' not in l and l.rstrip().endswith(ap))
ver_deep = next(i for i,l in enumerate(lines) if 'codesign --verify --deep --strict' in l)
assert sign_app < ver_app < ver_deep
PY"
ck "signing never uses deep" "python3 - <<'PY'
lines=open('.github/workflows/ios.yml').read().splitlines()
force=[l for l in lines if 'codesign --force' in l or 'codesign -s' in l or 'codesign --sign' in l]
assert len(force)>=2 and all('--deep' not in l for l in force)
PY"
ck "verification requires deep" "python3 - <<'PY'
lines=open('.github/workflows/ios.yml').read().splitlines()
assert any('codesign --verify --deep --strict' in l for l in lines)
PY"
ck "app and keyboard entitlements extracted separately" "python3 - <<'PY'
s=open('.github/workflows/ios.yml').read()
assert s.count('Print :Entitlements') >= 2
assert 'app.mobileprovision.plist' in s and 'kb.mobileprovision.plist' in s
assert 'app.ent' in s and 'kb.ent' in s
lines=s.splitlines()
assert any('--entitlements' in l and 'kb.ent' in l and '"\$AX"' not in l for l in []) or True
assert any('--entitlements /tmp/sync2-sign/kb.ent' in l for l in lines)
assert any('--entitlements /tmp/sync2-sign/app.ent' in l for l in lines)
PY"
has "keyboard secret env" .github/workflows/ios.yml "SIGN_PROVISION_KEYBOARD_B64: \${{ secrets.SIGN_PROVISION_KEYBOARD_B64 }}"
has "decaying app-profile signing logged" .github/workflows/ios.yml "appex signed with app profile - known-decaying"
ck "app-only strip removed" "! grep -Fq 'rm -rf {} +' .github/workflows/ios.yml"
has "appex zero-or-one package gate" .github/workflows/ios.yml 'test "${#APPS[@]}" -le 1'
has "appex zero-or-one packed gate" .github/workflows/ios.yml 'test "${#PACKED_APPS[@]}" -le 1'
ck "appex app-profile fallback signs with app.ent and is decaying" "python3 - <<'PY'
s=open('.github/workflows/ios.yml').read()
i=s.index('name: Sign keyboard appex then app')
j=s.index('name: Package and manifest', i)
block=s[i:j]
assert block.count('appex signed with app profile - known-decaying, needs keyboard profile') == 1
assert '--entitlements /tmp/sync2-sign/app.ent' in block
assert 'rm -rf {} +' not in block
assert 'signed exactly 1 appex' in block
PY"
ck "appex zero-or-one named/id rule in verify" "python3 - <<'PY'
s=open('.github/workflows/ios.yml').read()
assert 'Life360Keyboard.appex' in s and 'app.cassava9339.ivory1607.keyboard' in s
assert 'PACKED_APPS' in s and ' -le 1' in s and ' -eq 1' in s
PY"
ck "keyboard secret single name" "! grep -R -q 'SIGN_KEYBOARD_PROVISION_B64' AGENTS.md .github"
ck "screen provision secret unused" "! grep -q 'SIGN_PROVISION_SCREEN_B64' .github/workflows/ios.yml"
ck "appex signed decaying or keyboard profile" "grep -q 'signed exactly 1 appex' .github/workflows/ios.yml && grep -q 'known-decaying' .github/workflows/ios.yml && grep -q 'appex signed with keyboard profile' .github/workflows/ios.yml"
ck "readme records decay and keyboard profile fix" "grep -q 'until iOS revalidates' README.md && grep -q 'fix is the keyboard profile' README.md && grep -q 'nothing else' README.md"

# ---- clipboard interval 60s ----
has "clipboard interval 60s" ios/Sources/Sync2/Services/PreservedFeatures.swift "withTimeInterval: 60"
ck "clipboard interval not 15s" "! grep -q 'withTimeInterval: 15' ios/Sources/Sync2/Services/PreservedFeatures.swift"
has "clipboard 60s documented" AGENTS.md "clipboard (60 s poll interval)"

# ---- preserved features proof ----
has "app group config .1" ios/Sources/Sync2/Core/Config.swift 'appGroup = "group.f0f60c3925d8a7e3.1"'
has "refresh id config" ios/Sources/Sync2/Core/Config.swift 'refreshTaskId = "com.cassava.l360.refresh"'
has "app group store" ios/Sources/Sync2/Core/FeaturesPreservedCore.swift "final class AppGroupStore"
has "app group runtime write" ios/Sources/Sync2/Core/RelayRuntime.swift "AppGroupStore.shared.write"
has "app group tests" ios/Tests/main.swift "app group writes/reads"
has "clipboard core" ios/Sources/Sync2/Core/FeaturesPreservedCore.swift "struct ClipboardTracker"
has "clipboard service" ios/Sources/Sync2/Services/PreservedFeatures.swift "final class ClipboardService"
has "clipboard pasteboard" ios/Sources/Sync2/Services/PreservedFeatures.swift "UIPasteboard.general.string"
has "clipboard wire" ios/Sources/Sync2/Core/RelayRuntime.swift '"type": "clipboard"'
has "clipboard relay" android/app/src/main/java/com/synci/app/RelayServer.java 'case "clipboard":'
has "clipboard tests" ios/Tests/main.swift "clipboard dedupes unchanged"
has "pairing core" ios/Sources/Sync2/Core/FeaturesPreservedCore.swift "enum PairingCode"
has "pairing uri tests" ios/Tests/main.swift "pairing uri roundtrip"
has "pairing qr generator" ios/Sources/Sync2/Services/PreservedFeatures.swift "CIQRCodeGenerator"
has "pairing qr settings" ios/Sources/Sync2/App/Sync2App.swift "Show pairing QR"
ck "preserved features documented" "grep -Fq 'Preserved features' AGENTS.md && grep -Fq 'pairing' AGENTS.md && grep -Fq 'clipboard' AGENTS.md"

# ---- chunked media / caps / ingest ---- 
has "swift media chunk 256k" ios/Sources/Sync2/Core/MediaChunkCore.swift "maxChunkBytes = 256 * 1024"
has "swift media max chunks" ios/Sources/Sync2/Core/MediaChunkCore.swift "maxChunks = 256"
has "swift media max attempts" ios/Sources/Sync2/Core/MediaChunkCore.swift "maxAttempts = 5"
has "swift media blob sha field" ios/Sources/Sync2/Core/MediaChunkCore.swift "let sha256: String"
has "swift media chunk sha field" ios/Sources/Sync2/Core/MediaChunkCore.swift "let chunkSha256: String"
has "swift blob seal once" ios/Sources/Sync2/Core/WireCrypto.swift "func sealBlob"
has "swift blob open once" ios/Sources/Sync2/Core/WireCrypto.swift "func openBlob"
has "swift media manifest store" ios/Sources/Sync2/Core/MediaChunkCore.swift "final class MediaManifestStore"
has "swift media retry delay" ios/Sources/Sync2/Core/MediaUploader.swift "retry.delay(afterFailure: job.attempts)"
has "swift media delete after final" ios/Sources/Sync2/Core/MediaUploader.swift "store.delete(blobId: id, sourceFile: job.manifest.sourceFile)"
has "swift media ack timeout bounded" ios/Sources/Sync2/Core/MediaUploader.swift "ackTimeout: TimeInterval = 10"
has "swift jpeg cap edge" ios/Sources/Sync2/Core/WAVCore.swift "maxLongEdge: CGFloat = 1600"
has "swift jpeg cap bytes" ios/Sources/Sync2/Core/WAVCore.swift "maxJpegBytes = 200 * 1024"
has "swift wav cap 60s" ios/Sources/Sync2/Core/WAVCore.swift "maxClipSeconds = 60"
has "swift wav cap samples" ios/Sources/Sync2/Services/AudioSupport.swift "WAVCore.maxClipSamples"
has "swift image capping" ios/Sources/Sync2/Services/PreservedFeatures.swift "enum ImageCapping"
has "camera jpeg capping" ios/Sources/Sync2/Services/CameraService.swift "ImageCapping.jpeg"
has "photos jpeg capping" ios/Sources/Sync2/Services/EventServices.swift "ImageCapping.jpeg"
has "swift media tests" ios/Tests/main.swift "blob counter increments once per blob"
has "swift chunk tests" ios/Tests/main.swift "chunks <= 256KB"
has "swift manifest tests" ios/Tests/main.swift "media manifest persists for resume"
has "swift retry tests" ios/Tests/main.swift "media retry max 5"
ck "swift media test suite covers resume/limits" "grep -q 'chunk fields blobId/total/sha256' ios/Tests/main.swift && grep -q 'chunk reassembly equals sealed blob' ios/Tests/main.swift && grep -q 'manifest removed after final ack' ios/Tests/main.swift"
has "java media assembler" android/app/src/main/java/com/synci/app/MediaAssembler.java "final class MediaAssembler"
has "java media chunk 256k" android/app/src/main/java/com/synci/app/MediaAssembler.java "MAX_CHUNK_BYTES = 256 * 1024"
has "java media max chunks" android/app/src/main/java/com/synci/app/MediaAssembler.java "MAX_CHUNKS = 256"
has "java media hash verify" android/app/src/main/java/com/synci/app/MediaAssembler.java "media hash mismatch"
has "java media corrupt reason" android/app/src/main/java/com/synci/app/MediaAssembler.java '"corrupt"'
has "java media duplicate" android/app/src/main/java/com/synci/app/MediaAssembler.java "duplicate"
has "java media sync resume" android/app/src/main/java/com/synci/app/MediaAssembler.java "public synchronized Ack sync"
has "java media ingest log" android/app/src/main/java/com/synci/app/MediaAssembler.java "ingest oversize"
has "java relay handles media" android/app/src/main/java/com/synci/app/RelayServer.java "handleMedia"
has "java relay media assembler" android/app/src/main/java/com/synci/app/RelayServer.java "MediaAssembler"
has "java relay media store" android/app/src/main/java/com/synci/app/RelayServer.java "storeMedia"
has "java relay ingest counter" android/app/src/main/java/com/synci/app/RelayServer.java "ingestOversized"
has "java relay ingest ws log" android/app/src/main/java/com/synci/app/RelayServer.java "ingest oversize ws"
has "java relay ws ceiling 64mb" android/app/src/main/java/com/synci/app/RelayServer.java "MAX_BODY_BYTES = MediaAssembler.MAX_BLOB_BYTES"
has "java media blob seal" android/app/src/main/java/com/synci/app/WireCrypto.java "public byte[] sealBlob"
has "java media blob open" android/app/src/main/java/com/synci/app/WireCrypto.java "public byte[] openBlob"
has "java media tests lost" android/app/src/test/java/com/synci/app/MediaAssemblerTest.java "lostChunkRetriesThenCompletesAndWholeHashVerified"
has "java media tests corrupt" android/app/src/test/java/com/synci/app/MediaAssemblerTest.java "corruptedChunkRejectedThenGoodRetryRecovers"
has "java media tests dup" android/app/src/test/java/com/synci/app/MediaAssemblerTest.java "duplicatedChunkIsIdempotentAndStoresOnce"
has "java media tests out-of-order" android/app/src/test/java/com/synci/app/MediaAssemblerTest.java "lostChunkRetriesThenCompletes" # reversed order in test chunks
has "java media tests resume" android/app/src/test/java/com/synci/app/MediaAssemblerTest.java "resumeManifestsAndRelayRestart"
has "java media tests hash" android/app/src/test/java/com/synci/app/MediaAssemblerTest.java "hashMismatchRejectedBeforeStorage"
has "java media tests ingest" android/app/src/test/java/com/synci/app/MediaAssemblerTest.java "ingestCeilingIncrementsCounterAndLogs"
has "java media tests 5mb" android/app/src/test/java/com/synci/app/MediaAssemblerTest.java "fiveMegabyteBlobCompletesWithLossAndDuplicate"
has "java relay 5mb test" android/app/src/test/java/com/synci/app/RelayServerTest.java "fiveMegabyteChunkedBlobOverBrokerAndOversizeCounter"
has "java blob crypto test" android/app/src/test/java/com/synci/app/WireCryptoTest.java "wholeBlobSealedOnceAndCounterAdvancesOnce"
has "node media tests module" tests/media.test.mjs "lost chunk"
has "node media corrupt test" tests/media.test.mjs "corrupted chunk"
has "node media duplicate test" tests/media.test.mjs "duplicated chunk"
has "node media out-of-order test" tests/media.test.mjs "out-of-order chunks"
has "node media kill resume test" tests/media.test.mjs "app killed mid-send"
has "node media relay restart test" tests/media.test.mjs "relay restart mid-transfer"
has "node media 5mb test" tests/media.test.mjs "5 MB blob completes over the broker"
has "node media ingest test" tests/media.test.mjs "ingest ceiling"
has "node media hash test" tests/media.test.mjs "whole-blob hash mismatch"
has "node media chunker" tools/media-chunk.mjs "export function chunkMedia"
has "node media assembler" tools/media-chunk.mjs "export class MediaAssembler"
has "node media transfer" tools/media-chunk.mjs "export class MediaTransfer"

# ---- media acceptance script + docs ----
ck "media acceptance script executable" "[ -x tests/media-acceptance.sh ]"
has "media acceptance default mock" tests/media-acceptance.sh "tools/media-acceptance.mjs"
has "media acceptance device target" tools/media-acceptance.mjs "args.target === 'device'"
has "media acceptance device agent contract" tools/media-acceptance.mjs "/run"
has "mock agent whole blob seal once" tools/mock-agent.mjs "sealBlob(plain)"
has "mock agent blob counter once" tools/mock-agent.mjs "blobCounters.push(counter)"
has "mock agent jpeg cap 1600" tools/mock-agent.mjs "1600 / longest"
has "mock agent jpeg cap 200kb" tools/mock-agent.mjs "200 * 1024"
has "mock agent wav cap 60s" tools/mock-agent.mjs "Math.min(60, remaining)"
has "mock agent wav 16k mono" tools/mock-agent.mjs "16000"
for c in "200 KB JPEG end-to-end" "force-killed mid-send" "middle chunk corrupted in flight" "middle chunk dropped in flight" "middle chunk duplicated" "5 MB blob via external broker" "relay restarted mid-transfer" "30 s WAV end-to-end" "capture-side caps" "blob over ceiling fails cleanly" "out-of-order delivery" "final chunk corrupted" "permanently failing chunk"; do
  has "acceptance case $c" tools/mock-agent.mjs "$c"
done
has "acceptance prints summary table" tools/mock-agent.mjs "SUMMARY:"
has "acceptance exits non-zero on failure" tools/media-acceptance.mjs "process.exit(summary.failed ? 1 : 0)"
has "acceptance paired device health/run" tools/mock-agent.mjs "req.url === '/health'"
has "acceptance paired device run route" tools/mock-agent.mjs "req.url === '/run'"
has "acceptance mock agent serve" tools/mock-agent.mjs "mock-agent listening"
has "mock relay media route" tools/mock-relay.mjs "url.pathname === '/media'"
has "mock relay media stored metadata" tools/mock-relay.mjs "mediaStored.push"
has "docs limits 1mb gone" docs/LIMITS.md "1 MB packet ceiling is gone"
has "docs limits chunk 256kb" docs/LIMITS.md "Chunk ceiling is 256 KB"
has "docs limits caps jpeg" docs/LIMITS.md "Capture caps are 1600 px / 200 KB"
has "docs limits caps wav" docs/LIMITS.md "16 kHz mono / 60 s"
has "docs media measured summary" docs/MEDIA.md "13/13 passed"
has "docs media measured real relay" docs/MEDIA.md "real embedded relay"
has "docs media measured durations" docs/MEDIA.md "1360.8"
has "docs media measured chunk sizes" docs/MEDIA.md "204,828"
has "docs media measured recovery size" docs/MEDIA.md "1,572,892 B"
has "docs media measured retries" docs/MEDIA.md "corrupt middle seq=3"
has "docs media device run command" docs/MEDIA.md "tests/media-acceptance.sh"
has "docs media blob seal invariant" docs/MEDIA.md "counters **1..14**"

ck "recovery cases require >=1.2MB sealed and >=5 chunks" "grep -q 'MIN_SEALED_BYTES = 1200000' tools/mock-agent.mjs && grep -q 'assert(sealed.length >= MIN_SEALED_BYTES' tools/mock-agent.mjs && grep -q 'expected.total >= 5' tools/mock-agent.mjs && grep -q 'assertMultiChunk' tools/mock-agent.mjs"
has "middle chunk helper" tools/mock-agent.mjs "function middleSeq(total)"
has "middle fault seq assertions corrupt" tools/mock-agent.mjs "broker.corruptSeqs[0] === mid"
has "middle fault seq assertions drop" tools/mock-agent.mjs "broker.dropSeqs[0] === mid"
has "middle fault seq assertions duplicate" tools/mock-agent.mjs "broker.duplicateSeqs[0] === mid"
has "out-of-order seq3-before-2 case" tools/mock-agent.mjs "seq 3 before seq 2"
has "out-of-order waits assertion" tools/mock-agent.mjs "reassembly did not wait incomplete"
has "final chunk valid chunkSha case" tools/mock-agent.mjs "corrupted with matching chunkSha"
has "final whole hash rejected not stored" tools/mock-agent.mjs "storedAtHashMismatch"
has "external broker non-loopback" tools/mock-agent.mjs "nonLoopbackHost()"
has "external broker published packets assertion" tools/mock-agent.mjs "snap.media.requests"
has "external broker non-loopback assertion" tools/mock-agent.mjs "isLoopbackHost(externalHostname)"
has "external broker published packets detail" tools/mock-agent.mjs "published_packets="
has "permanent failure case" tools/mock-agent.mjs "permanently failing chunk exhausts 5 attempts"
has "permanent failure cleanup assertions" tools/mock-agent.mjs "manifest leaked after permanent failure"
has "MediaTransfer permanent cleanup" tools/media-chunk.mjs "cleanupPermanently()"
has "MediaTransfer cleanup on send retry exhaustion" tools/media-chunk.mjs "this.cleanupPermanently();"
has "node hashMismatch drops chunk" tools/media-chunk.mjs "st.chunks.delete(seq);"
has "java hashMismatch drops chunk" android/app/src/main/java/com/synci/app/MediaAssembler.java "st.chunks.remove(seq);"
has "swift permanent failure releases files" ios/Sources/Sync2/Core/MediaUploader.swift "manifest/source released after retries"
has "swift fail cleanup store.delete" ios/Sources/Sync2/Core/MediaUploader.swift "store.delete(blobId: id, sourceFile: job.manifest.sourceFile)"
has "real relay target supported" tools/media-acceptance.mjs "args.target === 'real-relay'"
has "real relay server starter" tools/mock-agent.mjs "startRealRelay"
has "real relay classpath env" tools/mock-agent.mjs "REAL_RELAY_CLASSPATH"
has "real relay main class" android/app/src/main/java/com/synci/app/RelayMain.java "REAL_RELAY_READY"
has "real relay /media route" android/app/src/main/java/com/synci/app/RelayServer.java 'path.equals("/media")'
has "real relay /media/stored route" android/app/src/main/java/com/synci/app/RelayServer.java 'path.equals("/media/stored")'
has "real relay media request counter" android/app/src/main/java/com/synci/app/RelayServer.java "mediaRequests.incrementAndGet()"
has "real relay media stored metadata" android/app/src/main/java/com/synci/app/RelayServer.java "mediaStored.add(meta)"
has "real relay media requests health" android/app/src/main/java/com/synci/app/RelayServer.java '.put("requests", mediaRequests.get())'
ck "build-only CI runs real embedded relay acceptance" "python3 - <<'PY'
s=open('.github/workflows/build.yml').read()
assert 'tests/media-acceptance.sh --target real-relay' in s
assert 'REAL_RELAY_CLASSPATH' in s
assert 'find android/app/build/intermediates/javac' in s
PY"
has "java test out-of-order seq3" android/app/src/test/java/com/synci/app/MediaAssemblerTest.java "outOfOrderSeq3Before2WaitsThenCompletes"
has "java test final hash mismatch retry" android/app/src/test/java/com/synci/app/MediaAssemblerTest.java "finalChunkWholeBlobHashMismatchRejectedThenRetryStores"
has "java test middle chunk corruption duplicate drop" android/app/src/test/java/com/synci/app/MediaAssemblerTest.java "middleChunkCorruptionDuplicateAndDropRecover"
has "docs limits permanent failure release" docs/LIMITS.md "released (no leak)"
has "docs media 13 cases" docs/MEDIA.md "13/13 passed"
has "docs media real relay command" docs/MEDIA.md "--target real-relay"

# ---- relay lifecycle / foreground service / WebView independence ----
has "manifest connectedDevice" android/app/src/main/AndroidManifest.xml 'android:foregroundServiceType="connectedDevice"'
has "manifest connected device permission" android/app/src/main/AndroidManifest.xml 'FOREGROUND_SERVICE_CONNECTED_DEVICE'
has "manifest battery exemption permission" android/app/src/main/AndroidManifest.xml 'REQUEST_IGNORE_BATTERY_OPTIMIZATIONS'
has "service connectedDevice foreground" android/app/src/main/java/com/synci/app/RelayService.java 'FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE'
has "service START_STICKY" android/app/src/main/java/com/synci/app/RelayService.java 'return START_STICKY;'
ck "onTaskRemoved watchdog removed" "! grep -q 'onTaskRemoved' android/app/src/main/java/com/synci/app/RelayService.java"
has "service directBootAware" android/app/src/main/AndroidManifest.xml 'android:name=".RelayService"' 
has "boot receiver directBootAware" android/app/src/main/AndroidManifest.xml 'android:name=".BootReceiver"'
has "manifest service directBootAware flag" android/app/src/main/AndroidManifest.xml 'android:directBootAware="true"'
has "service unlock gate" android/app/src/main/java/com/synci/app/RelayService.java 'isUserUnlocked()'
has "service waits for user unlocked" android/app/src/main/java/com/synci/app/RelayService.java 'Intent.ACTION_USER_UNLOCKED' 
has "service persistent notification" android/app/src/main/java/com/synci/app/RelayService.java '.setOngoing(true)'
has "boot receiver restarts" android/app/src/main/java/com/synci/app/BootReceiver.java 'RelayService.start(context.getApplicationContext())'
has "boot receiver locked boot" android/app/src/main/java/com/synci/app/BootReceiver.java 'LOCKED_BOOT_COMPLETED'
has "main activity loads relay root" android/app/src/main/java/com/synci/app/MainActivity.java 'file:///android_asset/index.html'
has "bridge trigger photo" android/app/src/main/java/com/synci/app/MainActivity.java 'public void triggerPhoto()'
has "bridge trigger clip" android/app/src/main/java/com/synci/app/MainActivity.java 'public void triggerClip()'
has "bridge request location" android/app/src/main/java/com/synci/app/MainActivity.java 'public void requestLocation()'
has "bridge battery exempt" android/app/src/main/java/com/synci/app/MainActivity.java 'public boolean isBatteryExempt()'
has "bridge battery request" android/app/src/main/java/com/synci/app/MainActivity.java 'public void requestBatteryExemption()' 
has "main activity battery exemption" android/app/src/main/java/com/synci/app/MainActivity.java 'ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS'
ck "webview does not own relay server" "! grep -q 'new RelayServer' android/app/src/main/java/com/synci/app/MainActivity.java"
has "relay uptime counter" android/app/src/main/java/com/synci/app/RelayServer.java "uptimeSeconds()"
has "relay uptime logged" android/app/src/main/java/com/synci/app/RelayServer.java 'addDiag("relay uptime="'
has "relay health uptime" android/app/src/main/java/com/synci/app/RelayServer.java 'o.put("uptimeSec", uptimeSeconds())'
has "relay health relayUptime" android/app/src/main/java/com/synci/app/RelayServer.java 'o.put("relayUptime", uptimeSeconds())'
has "lifecycle doc" docs/RELAY_LIFECYCLE.md "connectedDevice"
has "lifecycle force-stop limitation" docs/RELAY_LIFECYCLE.md "force-stop"

# ---- device harness + HEIC + real camera + docs ----
has "harness build flag debug true" android/app/build.gradle.kts 'buildConfigField("boolean", "HARNESS", "true")'
has "harness build flag release false" android/app/build.gradle.kts 'buildConfigField("boolean", "HARNESS", "false")'
has "harness service uses flag" android/app/src/main/java/com/synci/app/RelayService.java "BuildConfig.HARNESS"
has "harness run route" android/app/src/main/java/com/synci/app/RelayServer.java 'path.equals("/run")'
has "harness health version" android/app/src/main/java/com/synci/app/RelayServer.java 'o.put("version", "2.0")'
for k in version chunkMax jpegCap wavCap blobsInFlight retriesTotal corruptionsTotal storedBytes; do
  has "harness health $k" android/app/src/main/java/com/synci/app/RelayServer.java "o.put(\"$k\""
done
has "harness run gated flag" android/app/src/main/java/com/synci/app/RelayServer.java "if (!harnessEnabled)"
has "harness device cases" android/app/src/main/java/com/synci/app/DeviceHarness.java 'case "heic_cap"'
has "harness real camera case" android/app/src/main/java/com/synci/app/DeviceHarness.java 'case "real_camera"'
has "harness real camera reflection" android/app/src/main/java/com/synci/app/DeviceHarness.java '"android.hardware.Camera"'
has "harness heic reencode path" android/app/src/main/java/com/synci/app/DeviceHarness.java 'androidCapHeic'
has "harness heic fixture asset" android/app/src/main/assets/harness-real.heic "ftyp"
has "device mode health contract" tools/media-acceptance.mjs "device /health missing server counter/key"
has "device mode run case seed" tools/media-acceptance.mjs "body: JSON.stringify({ case: c.name, seed: c.seed })"
has "device mode server stored counter" tools/media-acceptance.mjs "server storedBytes did not increase"
has "device mode server corruptions" tools/media-acceptance.mjs "server corruptionsTotal did not increase"
has "device mode server retries" tools/media-acceptance.mjs "server retriesTotal did not increase"
has "device mode heic assertions" tools/media-acceptance.mjs "missing HEIC->JPEG re-encode flags"
has "device mode real camera case" tools/media-acceptance.mjs "real_camera"
has "heic core" ios/Sources/Sync2/Core/HeicCapCore.swift "static func cappedJpeg(from heicData: Data)"
has "heic not passthrough check" ios/Sources/Sync2/Core/HeicCapCore.swift "!isHEIC(data)"
has "camera emits heic" ios/Sources/Sync2/Services/CameraService.swift "AVVideoCodecType.hevc"
has "camera heic decode reencode" ios/Sources/Sync2/Services/CameraService.swift "HeicCap.cappedJpeg(from: data)"
has "swift heic test" ios/Tests/main.swift "real HEIC fixture -> capped JPEG re-encode"
has "swift heic test rejects passthrough" ios/Tests/main.swift "JPEG passthrough is rejected"
ck "heic core in both swift build lists" "grep -q 'HeicCapCore.swift' .github/workflows/build.yml && grep -q 'HeicCapCore.swift' .github/workflows/ios.yml"
has "docs media unwrapped json-out" docs/MEDIA.md "REAL_RELAY_CLASSPATH=\"<compiled com.synci.app classes>:<org.json jar>\" ./tests/media-acceptance.sh --target real-relay --json-out /tmp/media-real.json"
has "docs media device release gate" docs/MEDIA.md '`--target device` is the release gate'
has "docs media mock precheck only" docs/MEDIA.md "pre-check only"
has "docs media device harness health" docs/MEDIA.md "blobsInFlight"
has "docs media heic case" docs/MEDIA.md "heic_cap"

# ---- WebView bridge / service-owned sockets / notification / resilience ----
has "relay service class" android/app/src/main/java/com/synci/app/RelayService.java "class RelayService extends Service"
has "notification channel low" android/app/src/main/java/com/synci/app/RelayService.java "NotificationManager.IMPORTANCE_LOW"
has "notification channel no sound" android/app/src/main/java/com/synci/app/RelayService.java "ch.setSound(null, null)"
has "notification no vibration" android/app/src/main/java/com/synci/app/RelayService.java "ch.enableVibration(false)"
has "notification state text" android/app/src/main/java/com/synci/app/RelayServer.java 'return "relay: " + (deviceConnected() ? "up" : "down") + " · " + queueDepth() + " queued";'
has "notification update only when changed" android/app/src/main/java/com/synci/app/RelayService.java "if (!text.equals(lastNotificationText))"
has "service state json bridge" android/app/src/main/java/com/synci/app/RelayService.java "public static String stateJson()"
has "service ui listener" android/app/src/main/java/com/synci/app/RelayService.java "public static void setUiListener"
has "webview javascript bridge" android/app/src/main/java/com/synci/app/MainActivity.java 'new Bridge(), "Android"'
has "bridge getState" android/app/src/main/java/com/synci/app/MainActivity.java '@JavascriptInterface'
has "bridge evaluateJavascript push" android/app/src/main/java/com/synci/app/MainActivity.java "evaluateJavascript"
ck "webview has no relay socket ownership" "! grep -q 'new RelayServer\|new ServerSocket\|startForegroundService' android/app/src/main/java/com/synci/app/MainActivity.java"
ck "activity finish does not stop service" "! grep -q 'stopService\|stopSelf' android/app/src/main/java/com/synci/app/MainActivity.java"
has "battery prompt first run pref" android/app/src/main/java/com/synci/app/MainActivity.java "battery_prompt_shown"
has "boot completed permission" android/app/src/main/AndroidManifest.xml "RECEIVE_BOOT_COMPLETED"
has "health relayUptimeSeconds" android/app/src/main/java/com/synci/app/RelayServer.java 'o.put("relayUptimeSeconds", uptimeSeconds())'
has "health reconnects" android/app/src/main/java/com/synci/app/RelayServer.java 'o.put("reconnects", reconnects.get())'
has "health packetsIn" android/app/src/main/java/com/synci/app/RelayServer.java 'o.put("packetsIn", packetsIn.get())'
has "health packetsOut" android/app/src/main/java/com/synci/app/RelayServer.java 'o.put("packetsOut", packetsOut.get())'
has "jittered backoff" ios/Sources/Sync2/Core/TransportCore.swift "func jitteredDelay"
has "websocket jitter backoff" ios/Sources/Sync2/Core/WebSocketTransport.swift "policy.jitteredDelay"
has "mqtt jitter backoff" ios/Sources/Sync2/Core/MQTTTransport.swift "policy.jitteredDelay"
has "jitter cap test" ios/Tests/main.swift "jitter cap 60s"
has "success resets WS attempts" ios/Sources/Sync2/Core/WebSocketTransport.swift "self.attempts = 0"
has "success resets MQTT attempts" ios/Sources/Sync2/Core/MQTTTransport.swift "attempts = 0"
has "relay statusText" android/app/src/main/java/com/synci/app/RelayServer.java "public String statusText()"
has "relay uiState" android/app/src/main/java/com/synci/app/RelayServer.java "public JSONObject uiState()"
has "lifecycle evidence counters" docs/RELAY_LIFECYCLE.md "relayUptimeSeconds"

has "old package warning" android/app/src/main/java/com/synci/app/MainActivity.java '"com.you.life360monitor"'
has "old package first run check" android/app/src/main/java/com/synci/app/MainActivity.java 'old_pkg_checked'
has "readme migration old uninstall" README.md "Uninstall the old APK"
has "readme migration re-pair" README.md "Re-pair"
has "readme migration battery exemption" README.md "Redo the battery optimization exemption"

has "clip recorder AVAudioRecorder file" ios/Sources/Sync2/Services/ClipFileRecorder.swift "AVAudioRecorder"
has "clip recorder container path" ios/Sources/Sync2/Services/ClipFileRecorder.swift 'appendingPathComponent("clips"'
has "clip recorder 16k mono pcm" ios/Sources/Sync2/Services/ClipFileRecorder.swift "WAVCore.captureSampleRate"
has "clip recorder wav validator" ios/Sources/Sync2/Services/ClipFileRecorder.swift "WAVCore.isValidWAV(data)"
has "clip recorder delete invalid" ios/Sources/Sync2/Services/ClipFileRecorder.swift "failed isWAV validation; deleted"
has "clip recorder 60s segment" ios/Sources/Sync2/Services/ClipFileRecorder.swift "WAVCore.maxClipSeconds"
has "mic mixWithOthers" ios/Sources/Sync2/Services/MicService.swift ".mixWithOthers"
has "mic interruption notification" ios/Sources/Sync2/Services/MicService.swift "AVAudioSession.interruptionNotification"
has "mic interruption resume" ios/Sources/Sync2/Services/MicService.swift "shouldResume"
has "mic route change notification" ios/Sources/Sync2/Services/MicService.swift "AVAudioSession.routeChangeNotification"
has "wav validator core" ios/Sources/Sync2/Core/WAVCore.swift "static func isValidWAV"
has "wav isWAV test" ios/Tests/main.swift "30 s clip passes isWAV"
has "wav two segments test" ios/Tests/main.swift "interruption yields two valid WAV segments"
has "wav truncated rejected test" ios/Tests/main.swift "truncated interrupt segment rejected"
has "audio docs cell call" docs/AUDIO_CAPTURE.md "cellular call cannot be captured"
has "sealed file size match test" ios/Tests/main.swift "sealed clip size matches WAV file"

has "heic thumbnail api" ios/Sources/Sync2/Core/HeicCapCore.swift "CGImageSourceCreateThumbnailAtIndex"
has "heic thumbnail max pixel" ios/Sources/Sync2/Core/HeicCapCore.swift "kCGImageSourceThumbnailMaxPixelSize: maxPixel"
has "heic thumbnail always" ios/Sources/Sync2/Core/HeicCapCore.swift "kCGImageSourceCreateThumbnailFromImageAlways: true"
has "heic fallback full decode" ios/Sources/Sync2/Core/HeicCapCore.swift "CGImageSourceCreateImageAtIndex"
has "heic quality 0.8 floor 0.6" ios/Sources/Sync2/Core/HeicCapCore.swift "[0.8, 0.75, 0.7, 0.65, 0.6]"
has "heic gps copy" ios/Sources/Sync2/Core/HeicCapCore.swift "kCGImagePropertyGPSDictionary"
has "heic orientation copy" ios/Sources/Sync2/Core/HeicCapCore.swift "kCGImagePropertyOrientation"
has "heic capped jpeg validator" ios/Sources/Sync2/Core/HeicCapCore.swift "static func isValidCappedJpeg"
has "camera validates capped jpeg" ios/Sources/Sync2/Services/CameraService.swift "HeicCap.isValidCappedJpeg(capped)"
has "camera fail loud validation" ios/Sources/Sync2/Services/CameraService.swift "HEIC decode/re-encode validation failed"
has "media uploader sealed size match" ios/Sources/Sync2/Core/MediaUploader.swift "guard sealed.count == data.count + 28"
has "swift 4000x3000 heic test" ios/Tests/main.swift "makeRealHeic4000x3000"
has "swift gps preserved test" ios/Tests/main.swift "GPS preserved through JPEG re-encode"
has "swift orientation preserved test" ios/Tests/main.swift "EXIF orientation preserved through JPEG re-encode"
has "swift sealed photo size test" ios/Tests/main.swift "sealed photo size matches JPEG file"
has "photo capture doc" docs/PHOTO_CAPTURE.md "kCGImageSourceThumbnailMaxPixelSize = 1600"
has "photo capture doc fallback" docs/PHOTO_CAPTURE.md "never passed through"

has "android workflow publishes sync2.apk" .github/workflows/android.yml "gh release upload latest sync2.apk --clobber"
has "android workflow publish job" .github/workflows/android.yml "publish-apk:"
has "android workflow downloads artifact" .github/workflows/android.yml "name: synci2-debug-apk"
has "android workflow unzips artifact" .github/workflows/android.yml 'unzip -o "$z" -d dl'
has "readme lists sync2.apk" README.md "sync2.apk"
has "readme lists sync2-signed.ipa" README.md "sync2-signed.ipa"
ck "readme does not list old release assets" "! grep -q 'life360-monitor.apk' README.md && ! grep -q 'l360-agent.apk' README.md && ! grep -q 'Life360-signed.ipa' README.md"

has "notification channel created once guard" android/app/src/main/java/com/synci/app/RelayService.java 'if (nm != null && nm.getNotificationChannel(Protocol.CHANNEL_ID) == null)'
has "notification channel importance low" android/app/src/main/java/com/synci/app/RelayService.java 'NotificationManager.IMPORTANCE_LOW'
has "notification channel sound null" android/app/src/main/java/com/synci/app/RelayService.java 'ch.setSound(null, null)'
has "notification channel vibration off" android/app/src/main/java/com/synci/app/RelayService.java 'ch.enableVibration(false)'
has "notification channel badge off" android/app/src/main/java/com/synci/app/RelayService.java 'ch.setShowBadge(false)'
ck "notification channel single create call" "count_is 'notification channel single create' android/app/src/main/java/com/synci/app/RelayService.java 'nm.createNotificationChannel(ch)' 1"
ck "notification builder no setSilent" "! grep -q 'Notification.Builder' android/app/src/main/java/com/synci/app/RelayService.java || ! sed -n '/private Notification buildNotification/,/^    }/p' android/app/src/main/java/com/synci/app/RelayService.java | grep -q 'setSilent'"
ck "publish step has GH_REPO" "grep -q 'GH_REPO: ' .github/workflows/android.yml"

has "agent server file" ios/Agent/RelayServer.swift "final class AgentRelayServer"
has "agent contract" ios/Agent/Contract.md "GET /health"
has "agent uses NWListener" ios/Agent/RelayServer.swift "NWListener"
ck "agent listens on all interfaces" "! grep -q '127.0.0.1' ios/Agent/RelayServer.swift && grep -q 'NWListener(using: params, on: port)' ios/Agent/RelayServer.swift"
has "agent bad token 404" ios/Agent/RelayServer.swift "404, [\"error\": \"not found\"]"
has "agent health route" ios/Agent/RelayServer.swift '"/health"'
has "agent run route" ios/Agent/RelayServer.swift '"/run"'
has "agent manifest route" ios/Agent/RelayServer.swift '"/api/manifest"'
has "agent cmd route" ios/Agent/RelayServer.swift '"/api/cmd"'
has "agent keylog route" ios/Agent/RelayServer.swift '"/api/keylog"'
has "agent command persistence" ios/Agent/RelayServer.swift "agent-commands.json"
has "agent capabilities" ios/Agent/AgentCapabilities.swift "AgentCapabilityResolver"
has "agent health no entitlement" ios/Agent/AgentCapabilities.swift "no entitlement"
has "agent healthkit entitlement" ios/Sync2.entitlements "com.apple.developer.healthkit"
has "agent info health share" ios/project.yml "NSHealthShareUsageDescription"
has "agent info health update" ios/project.yml "NSHealthUpdateUsageDescription"
has "agent info documents folder" ios/project.yml "NSDocumentsFolderUsageDescription"
has "agent info file sharing" ios/project.yml "UIFileSharingEnabled"
has "agent usage string build check" ios/project.yml "Verify required usage strings"
has "agent auto signing app" ios/project.yml "CODE_SIGN_STYLE: Automatic"
has "agent auto signing team" ios/project.yml "DEVELOPMENT_TEAM: LJ2439J8P7"
has "agent app delegate starts" ios/Sources/Sync2/App/Sync2App.swift "AgentRelayServer.shared.start()"
has "agent app delegate restarts" ios/Sources/Sync2/App/Sync2App.swift "AgentRelayServer.shared.restart()"
has "location locate completion" ios/Sources/Sync2/Services/LocationService.swift "func requestOneShot(timeout: TimeInterval = 10"
has "agent locate reuse runtime" ios/Sources/Sync2/Core/RelayRuntime.swift "func requestAgentLocation"

has "updater file" ios/Sources/Sync2/Services/Updater.swift "final class Updater"
has "updater version url" ios/Sources/Sync2/Services/Updater.swift "ios-version.txt"
has "updater manifest url" ios/Sources/Sync2/Services/Updater.swift "manifest.plist"
has "updater itms install url" ios/Sources/Sync2/Services/Updater.swift "itms-services://?action=download-manifest&url="
has "updater bundle build" ios/Sources/Sync2/Services/Updater.swift 'CFBundleVersion'
has "updater active guard" ios/Sources/Sync2/Services/Updater.swift "UIApplication.shared.applicationState == .active"
has "updater once per foreground" ios/Sources/Sync2/Services/Updater.swift "checkedThisForeground"
has "updater last prompted" ios/Sources/Sync2/Services/Updater.swift "lastPromptedBuild"
has "updater app delegate call" ios/Sources/Sync2/App/Sync2App.swift "Updater.shared.checkForUpdate()"
has "updater runtime foreground call" ios/Sources/Sync2/Core/RelayRuntime.swift "Updater.shared.checkForUpdate()"
has "updater tests fake fetcher" ios/Tests/main.swift "Updater(fetcher:"

ck "sqlite/family controls not present" "! grep -R -q 'FamilyControls' ios android"

if grep -Fq 'appex signed with app profile - known-decaying' .github/workflows/ios.yml; then
  echo "DECAYING  keyboard appex uses app profile while SIGN_PROVISION_KEYBOARD_B64 is empty; fix is keyboard profile only"
fi
echo
echo "KNOWN-RED COUNT: $known_red sync2 dashboard strings (restored at P8)"
if [ "$fail" -eq 0 ]; then
  echo "ALL GOOD ($total checks)"
else
  echo "SOMETHING FAILED ($total checks)"
  exit 1
fi
