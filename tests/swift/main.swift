import Foundation

var passed = 0
func check(_ cond: @autoclosure () -> Bool, _ msg: String) {
    if !cond() {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
    passed += 1
}

func validWav(dataBytes: Int = 640) -> Data {
    var d = Data()
    func u32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
    func u16(_ v: Int) { var x = UInt16(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
    d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
    d.append(contentsOf: Array("WAVE".utf8))
    d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
    d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
    for i in 0..<dataBytes { d.append(UInt8((i % 31) + 1)) }
    return d
}

func headerOnlyWav(claimed: Int) -> Data {
    var d = validWav(dataBytes: 0)
    // Patch the RIFF and data sizes, leaving no payload bytes.
    let riff = UInt32(36 + claimed).littleEndian
    let dd = UInt32(claimed).littleEndian
    withUnsafeBytes(of: riff) { d.replaceSubrange(4..<8, with: $0) }
    withUnsafeBytes(of: dd) { d.replaceSubrange(40..<44, with: $0) }
    return d
}

func validJpeg() -> Data { Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 0xFF, 0xD9]) }

let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("l360-swift-\(UUID().uuidString)", isDirectory: true)
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }

// Media validation: accept complete nonempty fixtures, reject empty/header-only/truncated data.
check(MediaValidation.isWAV(validWav()), "complete WAV accepted")
check(!MediaValidation.isWAV(Data()), "empty WAV rejected")
check(!MediaValidation.isWAV(headerOnlyWav(claimed: 0)), "zero-length data chunk rejected")
check(!MediaValidation.isWAV(headerOnlyWav(claimed: 640)), "header-only truncated data rejected")
check(!MediaValidation.isWAV(validWav().dropLast(100)), "truncated WAV rejected")
check(MediaValidation.isJPEG(validJpeg()), "complete JPEG accepted")
check(!MediaValidation.isJPEG(Data()), "empty JPEG rejected")
check(!MediaValidation.isJPEG(Data([0xFF, 0xD8, 0xFF])), "header-only JPEG rejected")
check(!MediaValidation.isJPEG(validJpeg().dropLast()), "truncated JPEG rejected")

// Outbox: UUID ids, durable order, idempotent ack, over-cap never deletes unacked records.
let outFile = tmp.appendingPathComponent("outbox.jsonl")
let outbox = OutboxCore(fileURL: outFile, maxBytes: 40)
let idA = outbox.enqueue(["type": "alert", "title": "A"], makeId: { "id-a" })!
let idB = outbox.enqueue(["type": "location", "title": "B"], makeId: { "id-b" })!
check(outbox.enqueue(["type": "alert", "title": "A duplicate"], makeId: { "id-a" }) == nil, "duplicate pending id rejected")
check(idA == "id-a" && idB == "id-b", "caller supplied ids preserved")
check(outbox.count == 2, "pending id is not appended twice")
check(outbox.overCap, "over cap is reported without deleting")
check(outbox.ack("missing") == false, "unknown ack ignored")

// Delayed direct-send ack, stale/duplicate completion, and token guards.
let a1 = outbox.beginAttempt(transport: "sock")!
check(a1.id == "id-a" && outbox.inFlightID == "id-a", "sock attempt takes oldest record")
check(outbox.beginAttempt(transport: "sock") == nil, "concurrent flush cannot start second record")
check(outbox.complete(token: a1.token, ok: true), "delayed send completion accepted once")
check(!outbox.complete(token: a1.token, ok: true), "duplicate send completion rejected")
check(outbox.inFlightID == "id-a", "waiting ack remains in flight")
check(outbox.beginAttempt(transport: "mqtt") == nil, "no new record while waiting ack")
check(outbox.ack("id-a"), "relay ack removes confirmed record")
check(!outbox.ack("id-a"), "duplicate ack ignored")
check(outbox.count == 1, "only acked record removed")

// Send failure/retry and transport switch cancellation.
let a2 = outbox.beginAttempt(transport: "sock")!
check(a2.id == "id-b", "next record advances after ack")
check(outbox.complete(token: a2.token, ok: false), "failed socket send completes")
check(outbox.inFlightID == nil, "failed send returns to idle for retry")
let a2retry = outbox.beginAttempt(transport: "sock")!
check(a2retry.id == "id-b" && a2retry.token != a2.token, "retry creates fresh token")
check(!outbox.complete(token: a2.token, ok: true), "stale failed transport completion ignored")
check(!outbox.cancelActiveIfTransportChanged("sock"), "same transport keeps attempt")
check(outbox.cancelActiveIfTransportChanged("mqtt"), "transport switch cancels active attempt")
check(outbox.inFlightID == nil, "switched attempt is idle")
check(!outbox.complete(token: a2retry.token, ok: true), "cancelled token completion rejected")
let a2mqtt = outbox.beginAttempt(transport: "mqtt")!
check(a2mqtt.id == "id-b", "same record retried on new transport")
check(outbox.complete(token: a2mqtt.token, ok: true), "mqtt send completed")
check(!outbox.timeout(token: a2mqtt.token + 99), "wrong timeout token ignored")
check(outbox.timeout(token: a2mqtt.token), "ack timeout clears waiting state")
let a2retry2 = outbox.beginAttempt(transport: "mqtt")!
check(outbox.transportDead("sock") == false, "dead unrelated transport reports no reset")
check(outbox.inFlightID == "id-b", "dead unrelated transport leaves active record")
check(outbox.transportDead("mqtt") == true, "dead active transport resets attempt")
check(outbox.inFlightID == nil, "dead active transport cancels attempt")
check(!outbox.complete(token: a2retry2.token, ok: true), "dead transport callback rejected")
_ = outbox.beginAttempt(transport: "sock")

// Persistence across state-machine reconstruction, plus malformed line cleanup.
let restored = OutboxCore(fileURL: outFile, maxBytes: 120)
check(restored.count == 1, "unacked record reconstructed from disk")
check(restored.inFlightID == nil, "reconstruction starts idle")
let restoredAttempt = restored.beginAttempt(transport: "sock")!
check(restoredAttempt.id == "id-b", "reconstructed record order preserved")
restored.ack("id-b")
let emptyReload = OutboxCore(fileURL: outFile)
check(emptyReload.count == 0, "acked record not resurrected after restart")
try! "{bad json}\n".write(to: outFile, atomically: true, encoding: .utf8)
let repaired = OutboxCore(fileURL: outFile)
check(repaired.beginAttempt(transport: "sock") == nil && repaired.count == 0, "malformed line skipped")

// Batched persistence: a burst of enqueue mutations coalesces into one atomic rewrite.
let batchFile = tmp.appendingPathComponent("outbox-batch.jsonl")
let writesBefore = OutboxCore.batchWrites
let batchOut = OutboxCore(fileURL: batchFile, maxBytes: 2_000_000)
for i in 0..<100 { _ = batchOut.enqueue(["type": "alert", "title": "B\(i)"], makeId: { "batch-\(i)" }) }
OutboxCore.flushPending(for: batchFile)
let batchDelta = OutboxCore.batchWrites - writesBefore
check(batchDelta >= 1 && batchDelta <= 2, "enqueue burst batches outbox rewrites")
let batchReload = OutboxCore(fileURL: batchFile, maxBytes: 2_000_000)
check(batchReload.count == 100, "batched outbox flush preserves all records")

// Duplicate relay delivery simulation: retries reuse id; receiver stores seen ids durably once.
let seenFile = tmp.appendingPathComponent("seen.json")
var seen = Set<String>()
func relayReceive(_ line: String, acked: inout [String]) {
    guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
          let id = obj["id"] as? String else { return }
    if seen.insert(id).inserted {
        let data = try! JSONSerialization.data(withJSONObject: Array(seen))
        try! data.write(to: seenFile)
    }
    acked.append(id)
}
let simOut = OutboxCore(fileURL: tmp.appendingPathComponent("sim.jsonl"))
_ = simOut.enqueue(["type": "photo", "title": "pic"], makeId: { "same-id" })
let simSend = simOut.beginAttempt(transport: "sock")!
var acks: [String] = []
relayReceive(simSend.line, acked: &acks)
relayReceive(simSend.line, acked: &acks)
check(acks == ["same-id", "same-id"], "relay acknowledges duplicate retries")
seen = Set(try! JSONSerialization.jsonObject(with: Data(contentsOf: seenFile)) as! [String])
check(seen == ["same-id"], "relay processes duplicate id once across persistence")
_ = simOut.complete(token: simSend.token, ok: true)
simOut.ack("same-id")

// SocketCore: epochs, ready gating, bounded/ordered queue, stale callbacks, disconnect failures.
let sock = SocketCore()
check(sock.enqueue(epoch: sock.epoch + 1, text: "bad", completion: nil) == false, "wrong epoch enqueue rejected")
let e1 = sock.beginConnect()
var sockDone: [Bool] = []
check(sock.enqueue(epoch: e1, text: "one", requireReady: true, completion: { sockDone.append($0) }) == false, "requireReady rejects before open")
check(sock.markOpen(epoch: e1 + 1) == false, "stale open epoch rejected")
check(sock.markOpen(epoch: e1), "open epoch accepted")
check(!sock.markOpen(epoch: e1), "duplicate open ignored")
check(sock.enqueue(epoch: e1, text: "one", requireReady: true, completion: { sockDone.append($0) }), "first queued")
check(sock.enqueue(epoch: e1, text: "two", requireReady: true, completion: { sockDone.append($0) }), "second queued")
let si = sock.beginSend(epoch: e1)!
check(si.text == "one", "FIFO send order")
check(sock.finishSend(epoch: e1, token: si.token + 1, ok: true) == .stale, "wrong send token stale")
check(sock.finishSend(epoch: e1 + 1, token: si.token, ok: true) == .stale, "stale epoch completion rejected")
check(sock.finishSend(epoch: e1, token: si.token, ok: true) == .advanced, "completion advances queue")
check(sock.finishSend(epoch: e1, token: si.token, ok: true) == .stale, "duplicate completion stale")
check(sockDone == [true], "success completion fired once")
let si2 = sock.beginSend(epoch: e1)!
check(sock.finishSend(epoch: e1, token: si2.token, ok: false) == .failed, "failure doesn't drop record")
check(sock.queueCount == 1, "failed send remains queued")
let dropped = sock.disconnect(epoch: e1 + 1)
check(dropped == nil, "stale disconnect ignored")
let dropped2 = sock.disconnect(epoch: e1)!
check(dropped2.count == 1 && sock.queueCount == 0 && !sock.isReady, "disconnect reports queued failures and clears")
for cb in dropped2 { cb(false) }
check(sockDone == [true, false], "disconnect callback reports failure")
let e2 = sock.beginConnect()
check(!sock.markOpen(epoch: e1), "old epoch cannot reopen")
check(sock.markOpen(epoch: e2), "new epoch opens after reconnect")
check(sock.enqueue(epoch: e2, text: "three", completion: nil), "new queue after reconnect")
check(sock.beginSend(epoch: e2)?.text == "three", "reconnected queue sends")

// MqttCore: connect gating, packet ids start 2, one completion per publish, pending failure on disconnect.
let mqtt = MqttCore()
let me1 = mqtt.beginConnect()
check(!mqtt.connectionAccepted(epoch: me1, returnCode: 5), "bad CONNACK rejected")
check(mqtt.connectionAccepted(epoch: me1, returnCode: 0), "CONNACK accepted")
check(!mqtt.connectionAccepted(epoch: me1, returnCode: 0), "duplicate CONNACK ignored")
var mqttDone: [(UInt16, Bool)] = []
let pid1 = mqtt.trackPublish(epoch: me1, completion: { ok in mqttDone.append((2, ok)) })!
let pid2 = mqtt.trackPublish(epoch: me1, completion: { ok in mqttDone.append((3, ok)) })!
check(pid1 == 2 && pid2 == 3, "MQTT packet ids start at 2")
check(mqtt.hasPending(pid1), "publish tracked for PUBACK")
check(mqtt.completePublish(id: pid1, ok: true), "PUBACK completes publish")
check(!mqtt.completePublish(id: pid1, ok: true), "duplicate PUBACK ignored")
check(!mqtt.completePublish(id: 999, ok: true), "unknown PUBACK ignored")
check(mqtt.pendingCount == 1, "second publish still pending")
check(mqtt.disconnect(epoch: me1 + 1) == false, "stale MQTT disconnect ignored")
check(mqtt.disconnect(epoch: me1), "current MQTT disconnect accepted")
check(mqttDone.contains { $0.0 == 2 && $0.1 } && mqttDone.contains { $0.0 == 3 && !$0.1 }, "disconnect fails pending publish")
check(mqtt.pendingCount == 0 && !mqtt.isReady, "disconnect clears pending and readiness")
let me2 = mqtt.beginConnect()
check(!mqtt.connectionAccepted(epoch: me1, returnCode: 0), "old epoch CONNACK rejected")
check(mqtt.connectionAccepted(epoch: me2, returnCode: 0), "new MQTT epoch accepted")
check(mqtt.trackPublish(epoch: me2, completion: { _ in }) == 4, "packet ids continue after reconnect")
let idle = SocketCore()
for _ in 0..<500 { _ = idle.enqueue(epoch: idle.epoch, text: "x", completion: nil) }
check(!idle.enqueue(epoch: idle.epoch, text: "overflow", completion: nil), "socket queue bounded")

check(parseChannel("209") == 209, "parseChannel digits")
check(parseChannel(" 209\n") == 209, "parseChannel whitespace")
check(parseChannel("\u{FEFF}209") == 209, "parseChannel BOM")
check(parseChannel("209.0") == 209, "parseChannel integral decimal")
check(parseChannel("build 209") == nil, "parseChannel rejects prose")
check(parseChannel("") == nil, "parseChannel rejects empty")
check(parseChannel(nil) == nil, "parseChannel rejects nil")
check(parseChannel("<html>404</html>") == nil, "parseChannel rejects HTML")
check(parseChannel("-3") == nil, "parseChannel rejects negative")
check(parseChannel("999999999") == 999999999, "parseChannel max accepted")
check(parseChannel("1000000000") == nil, "parseChannel above max rejected")
check(MicDisarm.plan(mode: .onDemand, seconds: 60, cooldown: 0) == .disarm(after: 60), "mic disarm onDemand")
check(MicDisarm.plan(mode: .always, seconds: 60, cooldown: 0) == .disarm(after: 60), "mic disarm always")
check(MicDisarm.plan(mode: .voiceTrigger, seconds: 60, cooldown: 0) == .disarm(after: 60), "mic disarm voiceTrigger")
check(MicDisarm.plan(mode: .burst, seconds: 60, cooldown: 0) == .disarm(after: 60), "mic disarm burst")
check(MicDisarm.plan(mode: .voiceTrigger, seconds: -1, cooldown: 0) == .none, "mic disarm negative seconds none")
check(MicDisarm.plan(mode: .voiceTrigger, seconds: nil, cooldown: 0) == .none, "mic disarm nil seconds none")
check(MicDisarm.plan(mode: .voiceTrigger, seconds: 60, cooldown: 30) == .disarm(after: 90), "mic disarm cooldown adds")
check(MicDisarm.release(shouldRun: true, cooldownActive: false) == false, "mic release keeps hot shouldRun")
check(MicDisarm.release(shouldRun: false, cooldownActive: false) == true, "mic release idle")
check(MicDisarm.release(shouldRun: true, cooldownActive: true) == true, "mic release during cooldown")
check(MicDisarm.release(shouldRun: false, cooldownActive: true) == true, "mic release idle cooldown")
check(MicDisarm.cooldownActive(now: 1000, lastTrigger: 980, cooldown: 30) == true, "mic cooldown active")
check(MicDisarm.cooldownActive(now: 1000, lastTrigger: 960, cooldown: 30) == false, "mic cooldown expired")
check(MicDisarm.cooldownActive(now: 1000, lastTrigger: 0, cooldown: 0) == false, "mic cooldown zero")
check(MicDisarm.plan(mode: .onDemand, seconds: 60, cooldown: 0) == .disarm(after: 60), "mic disarm onDemand")
check(MicDisarm.plan(mode: .always, seconds: 60, cooldown: 0) == .disarm(after: 60), "mic disarm always")
check(MicDisarm.plan(mode: .voiceTrigger, seconds: 60, cooldown: 0) == .disarm(after: 60), "mic disarm voiceTrigger")
check(MicDisarm.plan(mode: .burst, seconds: 60, cooldown: 0) == .disarm(after: 60), "mic disarm burst")
check(MicDisarm.plan(mode: .voiceTrigger, seconds: -1, cooldown: 0) == .none, "mic disarm negative seconds none")
check(MicDisarm.plan(mode: .voiceTrigger, seconds: nil, cooldown: 0) == .none, "mic disarm nil seconds none")
check(MicDisarm.plan(mode: .voiceTrigger, seconds: 60, cooldown: 30) == .disarm(after: 90), "mic disarm cooldown adds")
check(MicDisarm.release(shouldRun: true, cooldownActive: false) == false, "mic release keeps hot shouldRun")
check(MicDisarm.release(shouldRun: false, cooldownActive: false) == true, "mic release idle")
check(MicDisarm.release(shouldRun: true, cooldownActive: true) == true, "mic release during cooldown")
check(MicDisarm.release(shouldRun: false, cooldownActive: true) == true, "mic release idle cooldown")
check(MicDisarm.cooldownActive(now: 1000, lastTrigger: 980, cooldown: 30) == true, "mic cooldown active")
check(MicDisarm.cooldownActive(now: 1000, lastTrigger: 960, cooldown: 30) == false, "mic cooldown expired")
check(MicDisarm.cooldownActive(now: 1000, lastTrigger: 0, cooldown: 0) == false, "mic cooldown zero")

// Update approval freeze: automatic paths never fetch/prompt/install; manual check only reports;
// installation happens only after explicit approval.
var autoFetch = 0, autoPrompt = 0, autoInstall = 0, autoPromptRemote = 0
let autoFlow = UpdateFlow(currentBuild: 209,
                          fetch: { autoFetch += 1; return 211 },
                          prompt: { autoPrompt += 1; autoPromptRemote = $0 },
                          install: { autoInstall += 1 })
for trigger in [UpdateTrigger.launch, .resume, .timer, .background] {
    autoFlow.run(trigger)
}
check(autoFetch == 0, "automatic update triggers make no network request")
check(autoPrompt == 0, "automatic update triggers produce no prompt")
check(autoInstall == 0, "automatic update triggers install nothing")
check(autoFlow.pendingRemote == 0, "automatic update triggers record no pending build")
check(UpdatePolicy.effect(.manualCheckTap) == .checkMetadata, "manual tap only checks metadata")
check(UpdatePolicy.effect(.launch) == .none && UpdatePolicy.effect(.resume) == .none &&
      UpdatePolicy.effect(.timer) == .none && UpdatePolicy.effect(.background) == .none,
      "automatic triggers have no update effect")
check(UpdatePolicy.effect(.confirmation, approved: false) == .none, "unapproved confirmation has no effect")

autoFlow.run(.manualCheckTap)
check(autoFetch == 1, "manual check still fetches version metadata")
check(autoPrompt == 1 && autoPromptRemote == 211, "manual check reports available build")
check(autoInstall == 0, "manual check does not install or open installer")
check(autoFlow.pendingRemote == 211, "manual check remembers pending build")

autoFlow.run(.confirmation, approved: false)
check(autoInstall == 0, "declined confirmation does not install")
autoFlow.run(.confirmation, approved: true)
check(autoInstall == 1, "approved confirmation installs once")
check(autoFlow.pendingRemote == 0, "approved confirmation consumes pending build")
autoFlow.run(.confirmation, approved: true)
check(autoInstall == 1, "second confirmation cannot reinstall without a new approved check")

var upFetch = 0, upPrompt = 0, upInstall = 0
let upFlow = UpdateFlow(currentBuild: 211,
                        fetch: { upFetch += 1; return 211 },
                        prompt: { _ in upPrompt += 1 },
                        install: { upInstall += 1 })
upFlow.run(.manualCheckTap)
check(upFetch == 1 && upPrompt == 0 && upInstall == 0 && upFlow.pendingRemote == 0,
      "manual check reports up to date without prompt or install")
let failedCheck = UpdateFlow(currentBuild: 209, fetch: { nil }, prompt: { _ in }, install: { })
failedCheck.run(.manualCheckTap)
check(failedCheck.fetchCalls == 1 && failedCheck.promptCalls == 0 && failedCheck.installCalls == 0,
      "malformed manual check does not prompt or install")
// Refresh protocol core: request ids are bounded, sync responses are correlated,
// and location refresh only requests a fix when enabled and authorized.
check(RefreshCore.requestId("  r1  ") == "r1", "refresh request id trims")
check(RefreshCore.requestId(nil) == "", "refresh nil id empty")
check(RefreshCore.requestId(String(repeating: "a", count: 120)).count == 100, "refresh request id bounded")
check(RefreshCore.syncResponseId(for: "r1") == "r1:sync", "refresh sync response id")
check(RefreshCore.syncResponseId(for: "") == "sync", "refresh empty sync response id")
let refreshAck = RefreshCore.response(requestId: "r1", ok: true, cameraLive: true, micOn: false,
                                     session: "s1", queued: 2)
check(refreshAck != nil, "refresh sync response built")
check(refreshAck?["type"] as? String == "sync", "refresh sync response type")
check(refreshAck?["id"] as? String == "r1:sync", "refresh sync response id field")
check(refreshAck?["requestId"] as? String == "r1", "refresh sync response request id")
check(refreshAck?["ok"] as? Bool == true, "refresh sync response ok")
check(refreshAck?["cameraLive"] as? Bool == true, "refresh reports current camera state")
check(refreshAck?["micOn"] as? Bool == false, "refresh reports current mic state")
check(refreshAck?["session"] as? String == "s1", "refresh reports current session")
check(refreshAck?["queued"] as? Int == 2, "refresh reports projected outbox depth")
check(RefreshCore.response(requestId: "  ", ok: true, cameraLive: false, micOn: false,
                           session: "-", queued: 0) == nil, "refresh rejects empty request id")
check(RefreshCore.shouldRequestFix(locationEnabled: true, authorized: true), "refresh fix when permitted")
check(!RefreshCore.shouldRequestFix(locationEnabled: false, authorized: true), "refresh fix respects disabled location")
check(!RefreshCore.shouldRequestFix(locationEnabled: true, authorized: false), "refresh fix respects denied permission")

print("swift transport tests passed: \(passed) checks")
