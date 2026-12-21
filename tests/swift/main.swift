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

// Normal safe updater: automatic paths fetch and offer a strictly newer valid build
// once, never loop prompts, never offer downgrades/malformed channels, and install
// only after explicit confirmation.
var autoFetch = 0, autoPrompt = 0, autoInstall = 0, autoPromptRemote = 0
let autoFlow = UpdateFlow(currentBuild: 209,
                          fetch: { autoFetch += 1; return 211 },
                          prompt: { autoPrompt += 1; autoPromptRemote = $0 },
                          install: { autoInstall += 1 })
for trigger in [UpdateTrigger.launch, .resume, .timer, .background] {
    autoFlow.run(trigger)
}
check(autoFetch == 4, "automatic update triggers fetch version metadata")
check(autoPrompt == 1 && autoPromptRemote == 211, "automatic triggers offer strictly newer build once")
check(autoInstall == 0, "automatic triggers never silently install")
check(autoFlow.pendingRemote == 211, "automatic offer remembers pending build")
autoFlow.run(.resume)
check(autoFetch == 5 && autoPrompt == 1, "repeated automatic checks do not prompt-loop for same build")
check(UpdatePolicy.effect(.launch) == .checkMetadata && UpdatePolicy.effect(.resume) == .checkMetadata &&
      UpdatePolicy.effect(.timer) == .checkMetadata && UpdatePolicy.effect(.background) == .checkMetadata,
      "automatic triggers check metadata")
check(UpdatePolicy.effect(.manualCheckTap) == .checkMetadata, "manual tap checks metadata")
check(UpdatePolicy.effect(.confirmation, approved: false) == .none, "unapproved confirmation has no effect")
autoFlow.run(.confirmation, approved: true)
check(autoInstall == 1, "approved confirmation installs once")
check(autoFlow.pendingRemote == 0, "approved confirmation consumes pending build")
autoFlow.run(.confirmation, approved: true)
check(autoInstall == 1, "second confirmation cannot reinstall without a new approved check")

var downFetch = 0, downPrompt = 0, downInstall = 0
let downFlow = UpdateFlow(currentBuild: 211, fetch: { downFetch += 1; return 209 },
                          prompt: { _ in downPrompt += 1 }, install: { downInstall += 1 })
downFlow.run(.launch)
downFlow.run(.confirmation, approved: true)
check(downFetch == 1 && downPrompt == 0 && downInstall == 0 && downFlow.pendingRemote == 0,
      "downgrade build is never offered or installed")

var declinePrompt = 0, declineInstall = 0
let declineFlow = UpdateFlow(currentBuild: 209, fetch: { 211 }, prompt: { _ in declinePrompt += 1 }, install: { declineInstall += 1 })
declineFlow.run(.launch)
declineFlow.run(.confirmation, approved: false)
declineFlow.run(.confirmation, approved: true)
check(declinePrompt == 1 && declineInstall == 0 && declineFlow.pendingRemote == 0,
      "declined update clears pending and cannot install without a new approved flow")

var upFetch = 0, upPrompt = 0, upInstall = 0
let upFlow = UpdateFlow(currentBuild: 211,
                        fetch: { upFetch += 1; return 211 },
                        prompt: { _ in upPrompt += 1 },
                        install: { upInstall += 1 })
upFlow.run(.launch)
check(upFetch == 1 && upPrompt == 0 && upInstall == 0 && upFlow.pendingRemote == 0,
      "up-to-date automatic check reports no update")
let failedCheck = UpdateFlow(currentBuild: 209, fetch: { nil }, prompt: { _ in }, install: { })
failedCheck.run(.manualCheckTap)
check(failedCheck.fetchCalls == 1 && failedCheck.promptCalls == 0 && failedCheck.installCalls == 0,
      "malformed version metadata does not prompt or install")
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

// KeyboardLogCore: every text change is captured with a unique id, duplicate
// callbacks are ignored, backspace-to-empty and re-editing a previous prefix are kept,
// batching/retry/restart/ack ordering is stable, and Unicode/multi-line are preserved.
var kbSeq = 0
let kbId: () -> String = { kbSeq += 1; return "kid-\(kbSeq)" }
let kb = KeyboardLogCore(idFactory: kbId, now: { 1000 })
check(kb.ingest(context: "o", edit: .insert("o"))?.text == "o", "keyboard captures first insert")
check(kb.ingest(context: "o", edit: nil) == nil, "keyboard ignores duplicate callback")
check(kb.ingest(context: "or", edit: .insert("r"))?.text == "r", "keyboard captures next insert delta")
check(kb.ingest(context: "or", edit: nil) == nil, "keyboard ignores duplicate next callback")
check(kb.ingest(context: "o", edit: .delete)?.text == "⌫", "keyboard captures delete event")
check(kb.ingest(context: "or", edit: .insert("r"))?.text == "r", "keyboard keeps distinct edit returning to previous prefix")
check(kb.ingest(context: "", edit: .delete)?.text == "⌫", "keyboard records backspace to empty")
check(kb.ingest(context: "", edit: .delete) == nil, "keyboard ignores repeated delete with no text change")
check(kb.pendingLines == ["o", "r", "⌫", "r", "⌫"], "keyboard preserves all per-edit events")
check(Set(kb.pendingIds).count == kb.pending.count, "keyboard assigns unique ids to distinct edits")
check(kb.pendingIds[0] != kb.pendingIds[2], "repeated prefix gets fresh id")

let nilCtx = KeyboardLogCore(idFactory: kbId, now: { 1100 })
check(nilCtx.ingest(context: nil, edit: .insert("🙂"))?.text == "🙂", "keyboard falls back to inserted text when context unavailable")
check(nilCtx.ingest(context: nil, edit: nil) == nil, "keyboard no duplicate callback without context")
check(nilCtx.ingest(context: nil, edit: .delete)?.text == "⌫", "keyboard records delete without context")
check(nilCtx.pendingLines == ["🙂", "⌫"], "keyboard keeps nil-context edit events")

var kbSeq2 = 0
let rapidId: () -> String = { kbSeq2 += 1; return "r-\(kbSeq2)" }
let rapid = KeyboardLogCore(maxBatch: 20, flushThreshold: 4, idFactory: rapidId, now: { 2000 })
for i in 1...60 {
    let ctx = String(repeating: "a", count: i % 17) + "😀\nline\(i)"
    _ = rapid.ingest(context: ctx, edit: .insert("x"))
}
check(rapid.pending.count == 60, "rapid edits all buffered")
check(rapid.shouldFlushNow, "rapid edits trigger immediate flush threshold")
let b1 = rapid.beginBatch()
check(b1 != nil && b1?.entries.count == 20, "first batch capped at 20")
check(b1?.lines == Array(rapid.pendingLines.prefix(20)), "batch lines match queued prefix")
check(b1?.lineIds == Array(rapid.pendingIds.prefix(20)), "batch ids match queued prefix")
check(rapid.beginBatch() == nil, "no concurrent batch while one is in flight")
check(rapid.fail(token: b1!.token), "failed batch releases in-flight state")
check(!rapid.fail(token: b1!.token), "stale fail token ignored")
let b2 = rapid.beginBatch()!
check(b2.token > b1!.token && b2.lineIds == b1!.lineIds, "retry reuses queued entries with fresh token")
_ = rapid.ingest(context: "new edit while sending", edit: .insert("new edit while sending"))
check(!rapid.ack(token: b1!.token), "stale ack token ignored")
check(rapid.pending.count == 61, "stale ack leaves queued entries intact")
check(rapid.ack(token: b2.token), "current ack removes sent batch")
check(rapid.pending.count == 41, "ack removes only acknowledged ids and keeps new edits")
check(rapid.pendingLines.contains("new edit while sending"), "new edit survives concurrent ack")
check(!rapid.ack(token: b2.token), "duplicate ack ignored")

let restarted = KeyboardLogCore(pendingLines: rapid.pendingLines, pendingIds: rapid.pendingIds, idFactory: kbId, now: { 3000 })
check(restarted.pendingLines == rapid.pendingLines, "restart preserves queued lines")
check(restarted.pendingIds == rapid.pendingIds, "restart preserves queued ids")
let rb = restarted.beginBatch()!
check(rb.lineIds == Array(rapid.pendingIds.prefix(20)), "restart retries same unacked ids")
check(restarted.ack(token: rb.token), "restarted core can acknowledge batch")

let dupIds = KeyboardLogCore(pendingLines: ["one", "two"], pendingIds: ["same", "same"], idFactory: kbId, now: { 3100 })
check(dupIds.pending.count == 2 && Set(dupIds.pendingIds).count == 2, "restart repairs duplicate persisted ids")

let uni = KeyboardLogCore(idFactory: kbId, now: { 3200 })
let mixed = "hi 👨‍👩‍👧‍👦🇺🇸👍🏽dé\nsecond line\t 123"
check(uni.ingest(context: nil, edit: .insert(mixed))?.text == mixed, "keyboard keeps emoji unicode and multiline exact")
let longEmoji = String(repeating: "👨‍👩‍👧‍👦", count: 80) + "tail"
let truncated = KeyboardLogCore.truncate(longEmoji)
check(truncated.unicodeScalars.count <= KeyboardLogCore.maxTextScalars, "keyboard truncation bounded by unicode scalars")
check(!truncated.contains("\u{FFFD}"), "keyboard truncation preserves valid graphemes")
check(longEmoji.hasSuffix(truncated), "keyboard keeps trailing text after truncation")

let similar = KeyboardLogCore(idFactory: kbId, now: { 3300 })
_ = similar.ingest(context: "hello", edit: .insert("hello"))
_ = similar.ingest(context: "hello!", edit: .insert("hello!"))
_ = similar.ingest(context: "hello!!", edit: .insert("hello!!"))
check(similar.pending.map { $0.text } == ["hello", "hello!", "hello!!"], "similar distinct edits all preserved")
check(Set(similar.pending.map { $0.id }).count == 3, "similar distinct edits have distinct ids")

// Refresh + reconnect + keyboard reactivation: an inactive extension keeps its
// persisted ordinary pending entries, then activation retries with the same ids
// so relay dedupe removes them once in order without duplicates.
let pendingOrdinary = KeyboardLogCore(pendingLines: ["ordinary hello", "ordinary hello world"],
                                      pendingIds: ["ord-r-1", "ord-r-2"], idFactory: kbId, now: { 4000 })
check(pendingOrdinary.pendingLines == ["ordinary hello", "ordinary hello world"], "inactive extension retains ordinary pending lines across refresh/reconnect")
check(pendingOrdinary.hasPending && pendingOrdinary.pending.count == 2, "inactive extension does not lose entries")
let reactivated = KeyboardLogCore(pendingLines: pendingOrdinary.pendingLines, pendingIds: pendingOrdinary.pendingIds,
                                  idFactory: kbId, now: { 4100 })
let act = reactivated.beginBatch()!
check(act.lines == ["ordinary hello", "ordinary hello world"], "reactivated batch preserves ordinary text order")
check(act.lineIds == ["ord-r-1", "ord-r-2"], "reactivated batch reuses persisted ids")
check(reactivated.fail(token: act.token), "reconnect retry releases batch without dropping entries")
let retry = reactivated.beginBatch()!
check(retry.lineIds == act.lineIds, "reconnect retry keeps the same ids")
check(reactivated.ack(token: retry.token), "reactivated ack clears sent entries")
check(reactivated.pendingLines.isEmpty && !reactivated.hasPending, "reactivated queue drains once")
check(!reactivated.ack(token: retry.token), "duplicate ack never resurrects pending entries")
check(KeylogFlushSignal.notification == "com.cassava9339.ivory1607.keylog.flush", "refresh uses fixed Darwin notification name")

// Per-edit delta capture, callback diffing, identical repeats, and no snapshot copies.
let delta = KeyboardLogCore(idFactory: kbId, now: { 5000 })
check(delta.ingest(context: "a", edit: .insert("a"))?.text == "a", "per-edit first char captured")
check(delta.ingest(context: "ab", edit: .insert("b"))?.text == "b", "per-edit second char captured as delta")
check(delta.ingest(context: "abc", edit: .insert("c"))?.text == "c", "per-edit third char captured as delta")
check(delta.pendingLines == ["a", "b", "c"], "no whole-context snapshots stored")
check(delta.ingest(context: "abc", edit: nil) == nil, "duplicate textDidChange callback ignored")
check(delta.ingest(context: "ab", edit: .delete)?.text == "⌫", "delete event captured without snapshot")
check(delta.ingest(context: "ab", edit: nil) == nil, "duplicate delete callback ignored")
let callbackOnly = KeyboardLogCore(idFactory: kbId, now: { 5100 })
check(callbackOnly.ingest(context: "hi", edit: .insert("hi"))?.text == "hi", "context fallback starting text captured")
check(callbackOnly.ingest(context: "hi there", edit: nil)?.text == " there", "callback diff captures appended delta only")
check(callbackOnly.ingest(context: "hi the", edit: nil)?.text == "⌫", "callback diff records deletion marker")
let repeated = KeyboardLogCore(idFactory: kbId, now: { 5200 })
check(repeated.ingest(context: nil, edit: .insert("same message"))?.text == "same message", "first identical message recorded")
check(repeated.ingest(context: nil, edit: .insert("same message"))?.text == "same message", "second identical message recorded")
check(repeated.pendingLines == ["same message", "same message"], "two identical messages both survive")
check(repeated.pendingIds[0] != repeated.pendingIds[1], "identical messages have distinct stable ids")

// More than 250 rapid edits while offline/Low Power Mode, then keyboard termination,
// app restart, relay retry/restart, and complete exactly-once drain.
var offlineSeq = 0
let offlineId: () -> String = { offlineSeq += 1; return "off-\(offlineSeq)" }
let offline = KeyboardLogCore(maxBatch: 20, flushThreshold: 4, idFactory: offlineId, now: { 6000 })
var expectedLines: [String] = []
for i in 0..<270 {
    let token = String(format: "edit-%03d", i) + (i % 13 == 0 ? "😀" : "") + (i % 17 == 0 ? "\n" : "")
    _ = offline.ingest(context: "field-\(i)", edit: .insert(token))
    expectedLines.append(token)
}
check(offline.pending.count == 270, "more than 250 rapid offline edits retained")
check(offline.pendingLines == expectedLines, "all offline edit deltas preserved in order")
check(Set(offline.pendingIds).count == 270, "offline edits have unique stable ids")
check(!offline.storageGap, "no gap condition for 270 retained edits")
let persisted = offline.encodedState()
check(persisted != nil && KeyboardLogCore.decodePending(persisted!)?.count == 270, "single-key JSON persists all entries")
let afterTermination = KeyboardLogCore(idFactory: offlineId, now: { 6100 }, persistedJSON: persisted)
check(afterTermination.pendingLines == expectedLines, "keyboard termination preserves every entry")
check(afterTermination.pendingIds == offline.pendingIds, "keyboard termination preserves stable ids")
let afterAppRestart = KeyboardLogCore(idFactory: offlineId, now: { 6200 }, persistedJSON: persisted)
check(afterAppRestart.pendingLines == expectedLines && afterAppRestart.pendingIds == offline.pendingIds,
      "app/device restart preserves every entry and id")
var deliveredLines: [String] = []
var seenDeliveryIds = Set<String>()
func deliverBatch(_ b: KeyboardBatch) {
    for (i, id) in b.lineIds.enumerated() {
        if seenDeliveryIds.insert(id).inserted { deliveredLines.append(b.lines[i]) }
    }
}
var cursor = afterAppRestart
var firstRelayAttempt = true
while let b = cursor.beginBatch() {
    deliverBatch(b)
    if firstRelayAttempt {
        check(cursor.fail(token: b.token), "lost ack releases first batch for retry")
        let retryBatch = cursor.beginBatch()!
        deliverBatch(retryBatch)
        check(cursor.ack(token: retryBatch.token), "relay retry ack clears delivered batch")
        firstRelayAttempt = false
    } else {
        check(cursor.ack(token: b.token), "subsequent batch acknowledged")
    }
}
check(deliveredLines == expectedLines, "every offline logical entry arrives exactly once in order")
check(!cursor.hasPending && seenDeliveryIds.count == 270, "offline queue drains exactly once after reconnect")

// Storage ceiling is handled by safe session coalescing or an explicit gap flag, never silent eviction.
let capped = KeyboardLogCore(maxPending: 3, idFactory: kbId, now: { 7000 })
for ch in ["a", "b", "c", "d", "e"] { _ = capped.ingest(context: "ctx-\(ch)", edit: .insert(ch)) }
check(capped.pendingLines.joined() == "abcde", "fresh same-session coalescing preserves every character")
check(capped.pending.count <= 3, "safe coalescing stays within ceiling")
check(!capped.storageGap, "coalescing avoids storage gap condition")
let hardCeiling = KeyboardLogCore(maxPending: 2, idFactory: kbId, now: { 7100 })
let bigA = String(repeating: "a", count: 199) + "1"
let bigB = String(repeating: "b", count: 199) + "2"
let bigC = String(repeating: "c", count: 199) + "3"
_ = hardCeiling.ingest(context: "one", edit: .insert(bigA))
_ = hardCeiling.ingest(context: "two", edit: .insert(bigB))
_ = hardCeiling.ingest(context: "three", edit: .insert(bigC))
check(hardCeiling.pending.count == 3, "storage ceiling never silently drops unacknowledged entries")
check(hardCeiling.storageGap && hardCeiling.gapNotice.contains("none discarded"), "storage ceiling reports explicit gap condition")
check(hardCeiling.pendingLines.joined().contains("1") && hardCeiling.pendingLines.joined().contains("2") && hardCeiling.pendingLines.joined().contains("3"),
      "all oversized entries remain durable")

// Call audio core: Record calls OFF suppresses all audio-session/mic work for
// the entire call; Record calls ON allows at most one recording attempt/session
// per call; failure is reported once and restore waits until every call ends.
var callOff = CallAudioCore()
check(callOff.beginCall(id: "call-a", mode: .always, listening: false, manualStop: false), "first active call begins once")
check(!callOff.beginCall(id: "call-a", mode: .always, listening: false, manualStop: false), "duplicate CallKit event ignored")
check(!callOff.planCallRecording(callID: "call-a", direction: "incoming", recordCalls: false), "record calls off starts no call recording")
check(!callOff.isRecordingCall && callOff.shouldSuppressMicStart && callOff.shouldSuppressAudioSession, "active call off suppresses mic and audio session")
check(!callOff.endCall(id: "unknown"), "unknown duplicate end ignored")
check(callOff.endCall(id: "call-a"), "last call end reported once")
check(callOff.planRestore(), "restore waits for call end")
check(callOff.restorePending && callOff.shouldSuppressAudioSession, "route settle keeps audio session suppressed")
let offRestored = callOff.consumeRestore()
check(offRestored?.mode == .always && offRestored?.listening == false && offRestored?.manualStop == false, "previous microphone mode restored after call")
check(callOff.consumeRestore() == nil, "restore consumed once")

var callOn = CallAudioCore()
_ = callOn.beginCall(id: "call-b", mode: .voiceTrigger, listening: true, manualStop: false)
check(callOn.planCallRecording(callID: "call-b", direction: "outgoing", recordCalls: true), "record calls on plans one call recording")
check(!callOn.planCallRecording(callID: "call-b", direction: "outgoing", recordCalls: true), "duplicate call start cannot create second session")
check(callOn.isRecordingCall && callOn.recordingDirection == "outgoing", "call session keeps direction")
check(CallAudioCore.maxRecordingAttempts == 1, "call recording performs at most one activation attempt")
check(callOn.markRecordingUnavailable(), "microphone failure reports once")
check(!callOn.markRecordingUnavailable(), "repeated microphone failure does not loop/report again")
check(callOn.recordUnavailable, "call audio unavailable state retained")
check(!callOn.endCall(id: "unknown"), "unrelated end does not finish active call")
check(callOn.endCall(id: "call-b") && callOn.planRestore(), "call end plans restore only after final call")
check(CallAudioCore.routeSettleDelay > 0, "restore delay lets audio route settle")
let onRestored = callOn.consumeRestore()
check(onRestored?.mode == .voiceTrigger && onRestored?.listening == true, "call restore returns pre-call mode")
check(!callOn.hasActiveCall && !callOn.isRecordingCall && !callOn.recordAttempted, "call state resets after restore")

// Call recovery validation and content identity.
let recoveryWav = validWav(dataBytes: 64_000)
let recoveryCheck = ClipRecoveryCore.validate(recoveryWav, minSeconds: 1.5)
if case .valid(let seconds, let hash) = recoveryCheck {
    check(seconds >= 1.9 && hash.count == 64, "valid WAV recording accepted with content hash")
} else {
    check(false, "valid WAV recording accepted with content hash")
}
check(ClipRecoveryCore.hash(recoveryWav) == ClipRecoveryCore.hash(recoveryWav), "content hash deterministic across filenames")
check(ClipRecoveryCore.validate(Data(), minSeconds: 1.5) == .unrecoverable(reason: "empty"), "empty recovery reports exact reason")
check(ClipRecoveryCore.validate(Data(repeating: 1, count: 44), minSeconds: 1.5) == .unrecoverable(reason: "too short"), "tiny recovery reports too short")
check(ClipRecoveryCore.validate(validWav(dataBytes: 100), minSeconds: 1.5) == .unrecoverable(reason: "too short"), "short WAV recovery reports too short")
check(ClipRecoveryCore.validate(Data(repeating: 0, count: 64), minSeconds: 1.5) == .unrecoverable(reason: "corrupt"), "corrupt recovery reports corrupt")
check(ClipRecoveryReason.alreadyTrimmed.rawValue == "already trimmed", "already trimmed reason documented")
check(ClipRecoveryCore.capturedAt(name: "clip-call-incoming-1700000000-abcd.wav", modified: nil) == 1700000000, "recovery preserves capture timestamp from name")
check(ClipRecoveryCore.direction(name: "clip-call-outgoing-1700000000-abcd.wav") == "outgoing", "recovery preserves call direction from name")

// Location diagnostics and one-shot cadence restoration.
check(LocationDiagnostic.precheck(locationEnabled: false, servicesEnabled: true, auth: .always, precise: true) == "location disabled",
      "locate reports location disabled")
check(LocationDiagnostic.precheck(locationEnabled: true, servicesEnabled: false, auth: .always, precise: true) == "location disabled",
      "locate reports system location services disabled")
check(LocationDiagnostic.precheck(locationEnabled: true, servicesEnabled: true, auth: .whenInUse, precise: true) == "permission not Always",
      "locate reports permission not Always")
check(LocationDiagnostic.precheck(locationEnabled: true, servicesEnabled: true, auth: .always, precise: false) == "precise location off",
      "locate reports precise location off")
check(LocationDiagnostic.precheck(locationEnabled: true, servicesEnabled: true, auth: .always, precise: true) == nil,
      "locate precheck passes when enabled")
check(LocationDiagnostic.timeoutReason(lowPower: true, background: true, offline: false) == "low power/background suspension",
      "timeout reports low power/background suspension")
check(LocationDiagnostic.timeoutReason(lowPower: false, background: false, offline: true) == "offline",
      "timeout reports offline")
check(LocationDiagnostic.timeoutReason(lowPower: true, background: false, offline: false) == "timeout",
      "timeout reports plain timeout when background is active")
check(LocationDiagnostic.authDenied.message == "permission denied", "location diagnostic authDenied case")
check(LocationDiagnostic.restricted.message == "permission restricted", "location diagnostic restricted case")
check(LocationDiagnostic.notDetermined.message == "permission not determined", "location diagnostic notDetermined case")
check(LocationDiagnostic.timeout.message == "timeout", "location diagnostic timeout case")
check(LocationDiagnostic.staleOnly.message == "stale fix only", "location diagnostic staleOnly case")
check(LocationDiagnostic.geocodeFailed.message == "reverse geocode failed", "location diagnostic geocodeFailed case")
check(LocationDiagnostic.noFix.message == "no fix", "location diagnostic noFix case")
check(LocationDiagnostic.allCases.count >= 7, "all locate failure paths represented")
check(LocationDiagnostic.authReason(.whenInUse) == "permission not Always", "whenInUse maps to permission not Always")
let oneShot = LocationOneShotCore(baseAccuracy: 100, highAccuracy: 5, timeoutSeconds: 8)
check(oneShot.accuracy == 100 && oneShot.cadenceRestored, "one-shot starts at base cadence")
let oneToken = oneShot.begin(now: 100)
check(oneShot.active && oneShot.accuracy == 5 && !oneShot.cadenceRestored, "one-shot raises accuracy temporarily")
check(!oneShot.timeout(token: oneToken, now: 107), "one-shot does not time out early")
check(oneShot.timeout(token: oneToken, now: 108) && oneShot.cadenceRestored, "one-shot timeout restores base cadence")
let oneToken2 = oneShot.begin(now: 200)
check(oneShot.finish(token: oneToken2) && oneShot.cadenceRestored, "fresh fix restores one-shot cadence")
check(!oneShot.finish(token: oneToken2), "stale one-shot completion ignored")

// Keyboard capture timestamps are monotonic and survive JSON restart.
let tsCore = KeyboardLogCore(idFactory: kbId, now: { 8000 })
_ = tsCore.ingest(context: "a", edit: .insert("a"))
_ = tsCore.ingest(context: "ab", edit: .insert("b"))
_ = tsCore.ingest(context: "abc", edit: .insert("c"))
check(tsCore.pending.count == 3, "three keylog edits buffered")
check(tsCore.pending[0].at < tsCore.pending[1].at && tsCore.pending[1].at < tsCore.pending[2].at,
      "keylog capture timestamps are monotonic even with constant clock")
let tsJSON = tsCore.encodedState()
let tsRestored = KeyboardLogCore(persistedJSON: tsJSON, idFactory: kbId, now: { 9000 })
check(tsRestored.pending.map { $0.id } == tsCore.pending.map { $0.id }, "keylog ids survive JSON restart")
check(tsRestored.pending.map { $0.at } == tsCore.pending.map { $0.at }, "keylog capture timestamps survive JSON restart")
check(tsRestored.pending.map { $0.session } == tsCore.pending.map { $0.session }, "keylog sessions survive JSON restart")

print("swift transport tests passed: \(passed) checks")
