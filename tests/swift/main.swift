import Foundation
import AVFoundation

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
let outbox = OutboxCore(fileURL: outFile, maxBytes: 2_000_000)
let idA = outbox.enqueue(["type": "alert", "title": "A"], makeId: { "id-a" })!
let idB = outbox.enqueue(["type": "location", "title": "B"], makeId: { "id-b" })!
check(outbox.enqueue(["type": "alert", "title": "A duplicate"], makeId: { "id-a" }) == nil, "duplicate pending id rejected")
check(idA == "id-a" && idB == "id-b", "caller supplied ids preserved")
check(outbox.count == 2, "pending id is not appended twice")
check(!outbox.overCap, "small outbox stays under cap")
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

// Outbox cap: protected loc survives filler eviction; under-cap drops nothing.
func outboxObj(_ line: String) -> [String: Any] {
    guard let d = line.data(using: .utf8),
          let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
    return o
}
let capFile = tmp.appendingPathComponent("outbox-cap.jsonl")
let capOut = OutboxCore(fileURL: capFile, maxBytes: 1_000_000)
let filler = String(repeating: "x", count: 8000)
for i in 0..<400 { _ = capOut.enqueue(["type": "alert", "title": "\(i)-\(filler)"], makeId: { "fill-\(i)" }) }
let capLocId = capOut.enqueue(["type": "loc", "lat": 1.5, "lon": 2.5, "t": 123.0, "stale": true], makeId: { "cap-loc" })
let capLocs = capOut.pendingLines.map(outboxObj).filter { ($0["type"] as? String) == "loc" }
check(capLocId == "cap-loc" && capLocs.count == 1 && (capLocs.first?["lat"] as? Double) == 1.5,
      "loc survives filler eviction")
check(capOut.dropped > 0, "over-cap filler evictions counted")
print("outbox cap gate: dropped=\(capOut.dropped) loc=\(capLocs.count)")
let underFile = tmp.appendingPathComponent("outbox-under.jsonl")
let underOut = OutboxCore(fileURL: underFile, maxBytes: 1_000_000)
_ = underOut.enqueue(["type": "alert", "title": "small"], makeId: { "under-cap" })
check(underOut.dropped == 0, "under cap drops nothing")
print("outbox under-cap gate: dropped=\(underOut.dropped)")
let headFile = tmp.appendingPathComponent("outbox-head.jsonl")
let headOut = OutboxCore(fileURL: headFile, maxBytes: 260)
_ = headOut.enqueue(["type": "alert", "title": "head"], makeId: { "head" })
_ = headOut.beginAttempt(transport: "sock")
for i in 0..<10 { _ = headOut.enqueue(["type": "alert", "title": String(repeating: "y", count: 80) + "\(i)"], makeId: { "tail-\(i)" }) }
check(headOut.pendingLines.first?.contains("head") == true && headOut.inFlightID == "head",
      "in-flight head retained under cap pressure")

// Location early-return emission: off-window fix queues stale true; live fix stale false.
let locOutOff = OutboxCore(fileURL: tmp.appendingPathComponent("loc-off.jsonl"), maxBytes: 1_000_000)
let offStale = LocationEmitCore.stale(locationEnabled: false, inWindow: true)
let offRec = LocationEmitCore.payload(lat: 10, lon: 20, speed: 0, heading: 0, acc: 5, t: 1700000000, stale: offStale)
let locOffId = locOutOff.enqueue(offRec, makeId: { "loc-off" })
let offQueued = outboxObj(locOutOff.pendingLines.first ?? "")
check(locOffId == "loc-off" && offStale && (offQueued["stale"] as? Bool) == true && (offQueued["type"] as? String) == "loc",
      "location off queues stale record")
let locOutLive = OutboxCore(fileURL: tmp.appendingPathComponent("loc-live.jsonl"), maxBytes: 1_000_000)
let onStale = LocationEmitCore.stale(locationEnabled: true, inWindow: true)
let onRec = LocationEmitCore.payload(lat: 11, lon: 21, speed: 0, heading: 0, acc: 5, t: 1700000001, stale: onStale)
_ = locOutLive.enqueue(onRec, makeId: { "loc-live" })
let liveQueued = outboxObj(locOutLive.pendingLines.first ?? "")
check(!onStale && (liveQueued["stale"] as? Bool) == false, "live location emits stale false")
print("location emit gates: stale=\(String(describing: offQueued["stale"])) live=\(String(describing: liveQueued["stale"]))")
var upRetry = UploadRetryCore()
check(upRetry.record(status: 400) == 3 && upRetry.failures == 1, "upload 400 counts failure and schedules 3s retry")
check(upRetry.record(status: 500) == 9 && upRetry.failures == 2, "upload retry backoff 9s")
check(upRetry.record(status: 500) == 27 && upRetry.record(status: 500) == 60, "upload retry backoff 27/60s")
check(upRetry.record(status: 200) == nil && upRetry.failures == 0 && upRetry.delay == nil, "upload 200 clears failure")
print("upload retry gate: failures=\(upRetry.failures) delay=\(String(describing: upRetry.delay))")

// Microphone input format wait and stale-running guard.
var micReads = 0
let micPoll = MicInputFormatCore.poll(read: { () -> (Double, Int) in
    micReads += 1
    return micReads <= 3 ? (0.0, 0) : (48000.0, 1)
}, valid: { $0.0 > 0 && $0.1 > 0 }, sleep: { _ in })
check(micPoll.value != nil && micPoll.reads == 4 && micPoll.value?.0 == 48000, "mic format succeeds on fourth non-zero read")
var zeroReads = 0
let micZero = MicInputFormatCore.poll(read: { () -> (Double, Int) in
    zeroReads += 1
    return (0.0, 0)
}, valid: { $0.0 > 0 && $0.1 > 0 }, sleep: { _ in })
check(micZero.value == nil && micZero.reads == 10 && zeroReads == 10, "mic all-zero format waits ten reads then fails")
check(MicInputFormatCore.maxReads == 10 && MicInputFormatCore.pollInterval == 0.1, "mic format poll is ten reads at 100 ms")
check(MicStartGuardCore.action(engineRunning: true, tapInstalled: false) == "reinstall", "running engine with no tap reinstalls")
check(MicStartGuardCore.action(engineRunning: true, tapInstalled: true) == "already", "running engine with tap skips")
print("mic format gate: fourth=\(micPoll.reads) zeroReads=\(micZero.reads) guard=\(MicStartGuardCore.action(engineRunning: true, tapInstalled: false))")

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

// KeyboardLogCore: per-edit durable capture, stable ids, byte budget, retries/restart.
var kbSeq = 0
let kbId: () -> String = { kbSeq += 1; return "kb-\(kbSeq)" }
let kb = KeyboardLogCore(idFactory: kbId, now: { 1000 })
check(kb.ingest(context: "o", edit: .insert("o"))?.text == "o", "keyboard captures first insert")
check(kb.ingest(context: "o", edit: nil) == nil, "keyboard ignores duplicate callback")
check(kb.ingest(context: "or", edit: .insert("r"))?.text == "r", "keyboard captures insert delta")
check(kb.ingest(context: "o", edit: .delete)?.text == "⌫", "keyboard captures backspace")
check(kb.ingest(context: "or", edit: nil) == nil, "keyboard ignores stale historical callback")
check(kb.pending.count == 3, "keyboard keeps every edit event")
check(Set(kb.pending.map { $0.id }).count == 3, "keyboard edit ids are distinct")
check(kb.pending[0].at < kb.pending[1].at && kb.pending[1].at < kb.pending[2].at, "keyboard capture timestamps monotonic")
var delClock = 10_000.0
let kbDelSlow = KeyboardLogCore(idFactory: kbId, now: { delClock })
_ = kbDelSlow.ingest(context: "c", edit: .delete)
delClock += 0.2
_ = kbDelSlow.ingest(context: "c", edit: .delete)
check(kbDelSlow.pendingLines == ["⌫", "⌫"], "two deletes identical context 200 ms apart both append")
var delFastClock = 11_000.0
let kbDelFast = KeyboardLogCore(idFactory: kbId, now: { delFastClock })
_ = kbDelFast.ingest(context: "c", edit: .delete)
delFastClock += 0.01
_ = kbDelFast.ingest(context: "c", edit: .delete)
check(kbDelFast.pendingLines == ["⌫"], "duplicate delete 10 ms apart appends once")
// Streaming downsampler must emit non-silent 16 kHz audio on every buffer, not stop after the first.
let srcFmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!
let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: 4800)!
srcBuf.frameLength = 4800
if let ch = srcBuf.floatChannelData?[0] {
    for i in 0..<4800 { ch[i] = Float(sin(Double(i) * 2.0 * Double.pi * 440.0 / 48000.0)) * 0.5 }
}
let ds = Downsampler()
ds.prepare(srcFmt)
var dsFrames = 0
var dsPeak: Float = 0
var dsBuffers = 0
for _ in 0..<5 {
    if let out = ds.process(srcBuf), let ch = out.floatChannelData?[0] {
        dsBuffers += 1
        dsFrames += Int(out.frameLength)
        for i in 0..<Int(out.frameLength) { dsPeak = max(dsPeak, abs(ch[i])) }
    }
}
check(dsBuffers == 5, "downsampler emits on every input buffer")
check(dsFrames >= 7900 && dsFrames <= 8100, "downsampler preserves 16 kHz frame count")
check(dsPeak > 0.3, "downsampler preserves non-silent audio")

let kbRing = KeyboardLogCore(maxBatch: 20, idFactory: kbId, now: { 12_000 })
for i in 0..<205 { _ = kbRing.ingest(context: "r\(i)", edit: .insert("x\(i)")) }
let ringDropped = kbRing.trimToRingCap(200)
check(ringDropped == 5 && kbRing.pending.count == 200, "local keyboard ring has a hard cap")
check(kbRing.pendingLines.first == "x5" && kbRing.pendingLines.last == "x204", "keyboard ring drops oldest entries")
let kbSame1 = KeyboardLogCore(idFactory: kbId, now: { 2000 })
_ = kbSame1.ingest(context: nil, edit: .insert("same message"))
_ = kbSame1.ingest(context: nil, edit: .insert("same message"))
check(kbSame1.pending.map { $0.text } == ["same message", "same message"], "identical messages both retained")
check(Set(kbSame1.pending.map { $0.id }).count == 2, "identical messages keep distinct ids")
// Capture-first: duplicate insert within 10 ms is retained while preferCapture is true.
var capClock = 7_000.0
let kbCap = KeyboardLogCore(idFactory: kbId, now: { capClock })
_ = kbCap.ingest(context: "a", edit: .insert("a"))
capClock += 0.01
_ = kbCap.ingest(context: "a", edit: .insert("a"))
check(kbCap.pendingLines == ["a", "a"], "capture-first keeps duplicate insert within 10 ms")
print("capture-first gate: \(kbCap.pendingLines)")
// Flip the test override false: the same case suppresses the duplicate.
KeyboardLogCore.preferCaptureOverride = false
var supClock = 8_000.0
let kbSup = KeyboardLogCore(idFactory: kbId, now: { supClock })
_ = kbSup.ingest(context: "a", edit: .insert("a"))
supClock += 0.01
_ = kbSup.ingest(context: "a", edit: .insert("a"))
check(kbSup.pendingLines == ["a"], "suppression drops duplicate insert within 10 ms when flag false")
print("suppression gate: \(kbSup.pendingLines)")
KeyboardLogCore.preferCaptureOverride = nil

let kbUni = KeyboardLogCore(idFactory: kbId, now: { 3000 })
let kbMixed = "hi 👨‍👩‍👧‍👦🇺🇸👍🏽dé\nsecond line\t123"
check(kbUni.ingest(context: nil, edit: .insert(kbMixed))?.text == kbMixed, "keyboard preserves unicode newline and tabs")

var offSeq = 0
let offId: () -> String = { offSeq += 1; return "off-\(offSeq)" }
let off = KeyboardLogCore(maxBatch: 20, flushThreshold: 4, idFactory: offId, now: { 4000 })
var expected: [String] = []
for i in 0..<270 {
    let t = "edit-\(i)" + (i % 13 == 0 ? "😀" : "") + (i % 17 == 0 ? "\n" : "")
    _ = off.ingest(context: "field-\(i)", edit: .insert(t))
    expected.append(t)
}
check(off.pending.count == 270, "more than 250 rapid edits retained")
check(off.pendingLines == expected, "all rapid edit deltas preserved in order")
check(!off.storageGap, "270 entries fit byte budget")
let json = off.encodedState()
let restarted = KeyboardLogCore(idFactory: offId, now: { 5000 }, persistedJSON: json)
check(restarted.pendingLines == expected && restarted.pendingIds == off.pendingIds, "restart preserves entries and ids")
var delivered: [String] = []
var deliveredIds = Set<String>()
var cursor = restarted
var first = true
while let b = cursor.beginBatch() {
    for (i, id) in b.lineIds.enumerated() { if deliveredIds.insert(id).inserted { delivered.append(b.lines[i]) } }
    if first {
        check(cursor.fail(token: b.token), "lost ack retries batch")
        let retry = cursor.beginBatch()!
        for (i, id) in retry.lineIds.enumerated() { if deliveredIds.insert(id).inserted { delivered.append(retry.lines[i]) } }
        check(cursor.ack(token: retry.token), "retry acknowledges once")
        first = false
    } else {
        check(cursor.ack(token: b.token), "batch acknowledged")
    }
}
check(delivered == expected, "all entries arrive exactly once in order")

let budget = KeyboardLogCore(maxBytes: 4096, maxBatch: 20, idFactory: kbId, now: { 6000 })
let bigParts = (0..<80).map { i in String(repeating: "x", count: 180) + "\(i)" }
for (i, t) in bigParts.enumerated() { _ = budget.ingest(context: "ctx-\(i)", edit: .insert(t)) }
check(budget.totalBytes > 4096, "storage holds over-budget data rather than evicting")
check(budget.storageGap && budget.gapNotice.contains("none discarded"), "storage ceiling is explicit")
let kept = budget.pendingLines.joined()
check(bigParts.allSatisfy { kept.contains("\($0.suffix(3))") }, "over-budget entries remain present")
let batch = budget.beginBatch()!
check(batch.ats.count == batch.lines.count && batch.sessions.count == batch.lines.count, "batch carries capture times and sessions")
check(UpdateBanner.comparison(installed: 209, offered: 211) == "offered > installed", "update comparison newer")
check(UpdateBanner.comparison(installed: 211, offered: 211) == "offered == installed", "update comparison equal")
check(UpdateBanner.comparison(installed: 211, offered: 209) == "offered < installed", "update comparison older")
check(UpdateBanner.text(installed: 209, offered: 211).contains("installed 209") && UpdateBanner.text(installed: 209, offered: 211).contains("offered 211") && UpdateBanner.text(installed: 209, offered: 211).contains("offered > installed"), "update banner logs installed offered comparison")

// CallAudioCore: recording OFF never starts/stops a session; duplicate call events reconcile once.
let offCalls = CallAudioCore()
let offStart = offCalls.event(id: "ck-off", peer: "+15550100", direction: "outgoing", phase: "start", at: 100, recordCalls: false)
let offDup = offCalls.event(id: "tel-off", peer: "+15550100", direction: "outgoing", phase: "start", at: 101, recordCalls: false)
let offEnd = offCalls.event(id: "ck-off", peer: "+15550100", direction: "outgoing", phase: "end", at: 110, recordCalls: false)
let offEndDup = offCalls.event(id: "tel-off", peer: "+15550100", direction: "outgoing", phase: "end", at: 111, recordCalls: false)
check(offStart.action == "" && offDup.duplicate && offEnd.action == "" && offEndDup.action == "", "record calls OFF never touches audio session")
let onCalls = CallAudioCore()
let s1 = onCalls.event(id: "ck-1", peer: "+15550101", direction: "outgoing", phase: "start", at: 200, recordCalls: true)
let s2 = onCalls.event(id: "tel-1", peer: "+15550101", direction: "outgoing", phase: "start", at: 201, recordCalls: true)
let sDup = onCalls.event(id: "ck-1", peer: "+15550101", direction: "outgoing", phase: "start", at: 202, recordCalls: true)
check(s1.action == "start" && s1.session == "call-1" && s1.direction == "outgoing", "first call event starts one session")
check(s2.action == "" && s2.duplicate && sDup.action == "" && sDup.duplicate, "duplicate CallKit/Telephony starts do not churn session")
let ce1 = onCalls.event(id: "ck-1", peer: "+15550101", direction: "outgoing", phase: "end", at: 320, recordCalls: true)
let ce2 = onCalls.event(id: "tel-1", peer: "+15550101", direction: "outgoing", phase: "end", at: 321, recordCalls: true)
let ce3 = onCalls.event(id: "tel-1", peer: "+15550101", direction: "outgoing", phase: "end", at: 322, recordCalls: true)
check(ce1.action == "" && ce1.duplicate, "first alias end does not stop the shared session")
check(ce2.action == "stop" && ce2.session == "call-1" && ce2.seconds == 121, "last alias end stops once with duration")
check(ce3.action == "" && ce3.duplicate, "duplicate end does not stop twice")
let late = onCalls.event(id: "ck-1", peer: "+15550101", direction: "outgoing", phase: "start", at: 322, recordCalls: true)
check(late.action == "" && late.duplicate, "late duplicate start after end is ignored")
let next = onCalls.event(id: "ck-2", peer: "+15550102", direction: "incoming", phase: "start", at: 500, recordCalls: true)
check(next.action == "start" && next.session == "call-2", "next distinct call gets a fresh session")
let trace = AudioTraceCore.line(event: "route-change", detail: "outputs=Speaker", at: 1234.5, thread: "bg")
check(trace.contains("ts=1234.500") && trace.contains("thread=bg") && trace.contains("route-change"), "audio trace carries timestamp and thread")

// ClipRecoveryCore: valid pending/temp WAVs recover once before trim; unrecovered/active/uploading never trimmed.
let clipFiles = [
    ClipRecoveryCore.File(name: "old.wav", bytes: 4_000_000, modified: 10, valid: true, active: false),
    ClipRecoveryCore.File(name: "new.wav", bytes: 4_000_000, modified: 20, valid: true, active: false),
    ClipRecoveryCore.File(name: "active.wav", bytes: 4_000_000, modified: 30, valid: true, active: true),
    ClipRecoveryCore.File(name: "uploading.wav", bytes: 4_000_000, modified: 40, valid: true, active: false),
    ClipRecoveryCore.File(name: "already.wav", bytes: 4_000_000, modified: 5, valid: true, active: false),
    ClipRecoveryCore.File(name: "bad.wav", bytes: 10, modified: 1, valid: false, active: false)
]
let clipPlan = ClipRecoveryCore.plan(files: clipFiles, uploading: ["uploading.wav"],
                                     recovered: ["already.wav"], maxCount: 1, maxBytes: 8_000_000)
check(clipPlan.recover == ["old.wav", "new.wav"], "every valid new pending WAV is recovered in one pass")
check(clipPlan.removeInvalid == ["bad.wav"], "invalid pending WAV removed without touching active/valid")
check(clipPlan.trim == ["already.wav"], "trim runs after recovery and never trims recovered-this-pass, uploading, active or unrecovered files")
let again = ClipRecoveryCore.plan(files: clipFiles,
                                  uploading: ["uploading.wav", "old.wav", "new.wav"],
                                  recovered: ["already.wav"], maxCount: 1, maxBytes: 8_000_000)
check(again.recover.isEmpty, "duplicate recovery pass does not re-recover uploading files")
let protectedTrim = ClipRecoveryCore.trim(files: clipFiles, uploading: ["uploading.wav"],
                                          recovered: Set(["already.wav"]), maxCount: 0, maxBytes: 1)
check(protectedTrim == ["already.wav"], "never trim an unrecovered pending file")
let blank = ClipRecoveryCore.plan(files: [
    ClipRecoveryCore.File(name: "x.wav", bytes: 100, modified: 1, valid: true, active: false)
], uploading: [], recovered: [], maxCount: 0, maxBytes: 0)
check(blank.recover == ["x.wav"] && blank.trim.isEmpty, "newly recovered clip is protected from same-pass trim")

// SessionReleaseCore: live-mic disarm gives a call-start grace window before keepalive reasserts.
check(SessionReleaseCore.graceSeconds == 5, "disarm keepalive suppression window")
check(SessionReleaseCore.canReassert(suppressedUntil: 100, callHold: false, at: 101), "reassert allowed after suppression window")
check(!SessionReleaseCore.canReassert(suppressedUntil: 100, callHold: false, at: 100), "boundary still suppressed")
check(SessionReleaseCore.canReassert(suppressedUntil: 100, callHold: false, at: 106), "reassert allowed after grace")
check(!SessionReleaseCore.canReassert(suppressedUntil: 0, callHold: true, at: 999), "call hold blocks keepalive reassert")
check(SessionReleaseCore.suppressedUntil(at: 200) == 205, "disarm suppression timestamp")

// Recording toggle: persisted key/decoding, mid-call start/finalize, idle OFF inert.
check(FeatureStoreCore.key("callRec") == "f_callRec", "callRec persisted key")
check(FeatureStoreCore.decode(true, defaultOn: false), "stored true survives restart with false default")
check(!FeatureStoreCore.decode(nil, defaultOn: false), "missing callRec decodes false default")
check(!FeatureStoreCore.decode(false, defaultOn: true), "stored false overrides true default")
let midCall = CallAudioCore()
let midStartOff = midCall.event(id: "ck-mid", peer: "+15550199", direction: "incoming",
                                phase: "start", at: 100, recordCalls: false)
check(midStartOff.action == "", "record OFF at call start does not touch session")
let midOn = midCall.setRecording(true, at: 130)
check(midOn.count == 1 && midOn[0].action == "start" && midOn[0].session == "call-1", "ON mid-call starts capture for remainder")
check(midCall.setRecording(true, at: 131).isEmpty, "repeated ON mid-call does not churn session")
let midOff = midCall.setRecording(false, at: 160)
check(midOff.count == 1 && midOff[0].action == "stop" && midOff[0].session == "call-1" && midOff[0].seconds == 30, "OFF mid-call finalizes current clip once")
check(midCall.setRecording(false, at: 161).isEmpty, "repeated OFF mid-call is inert")
let midEnd = midCall.event(id: "ck-mid", peer: "+15550199", direction: "incoming",
                           phase: "end", at: 200, recordCalls: false)
check(midEnd.action == "", "call end after mid-call OFF does not emit a second stop")
let idleOff = CallAudioCore()
check(idleOff.setRecording(false, at: 1).isEmpty, "toggling OFF with no active call emits no session action")
let micOffMid = CallAudioCore()
_ = micOffMid.event(id: "ck-mic", peer: "+15550200", direction: "outgoing",
                    phase: "start", at: 10, recordCalls: false)
check(micOffMid.setRecording(false, at: 20).isEmpty, "effective OFF during call cannot activate capture")
print("swift transport tests passed: \(passed) checks")

// LocWatchCore: bounded auto-record decision gates, streak, cooldown, hourly cap, silence, battery.
func lw(enabled: Bool = true, inWindow: Bool = true, micOn: Bool = true, listening: Bool = false,
        callHold: Bool = false, alwaysOn: Bool = false, online: Bool = false,
        offlineStreak: Int = 3, silentFor: TimeInterval = 0, sinceLastBurst: TimeInterval = 120,
        burstsThisHour: Int = 0, lowPower: Bool = false, charging: Bool = false,
        batteryLevel: Int = 50) -> Bool {
    LocWatchCore.shouldBurst(enabled: enabled, inWindow: inWindow, micOn: micOn, listening: listening,
                             callHold: callHold, alwaysOn: alwaysOn, online: online,
                             offlineStreak: offlineStreak, silentFor: silentFor,
                             sinceLastBurst: sinceLastBurst, burstsThisHour: burstsThisHour,
                             lowPower: lowPower, charging: charging, batteryLevel: batteryLevel)
}
check(lw(), "locwatch baseline offline burst allowed")
check(!lw(enabled: false), "locwatch disabled gate")
check(!lw(inWindow: false), "locwatch window gate")
check(lw(micOn: false), "locwatch mic off still allowed")
check(!lw(listening: true), "locwatch listening gate")
check(!lw(callHold: true), "locwatch call gate")
check(lw(alwaysOn: true), "locwatch always on allowed")
check(!lw(offlineStreak: 2), "locwatch offline streak 2 no")
check(lw(offlineStreak: 3), "locwatch offline streak 3 yes")
check(!lw(sinceLastBurst: 119), "locwatch cooldown 119 no")
check(lw(sinceLastBurst: 120), "locwatch cooldown 120 yes")
check(!lw(burstsThisHour: 6), "locwatch hourly cap no")
check(lw(burstsThisHour: 5), "locwatch hourly cap yes")
check(!lw(online: true, silentFor: 599), "locwatch silence 599 no")
check(lw(online: true, silentFor: 600), "locwatch silence 600 yes")
check(lw(online: false, silentFor: 0), "locwatch offline silent 0 yes")
check(!lw(charging: false, batteryLevel: 15), "locwatch low battery not charging no")
check(lw(charging: true, batteryLevel: 15), "locwatch low battery charging yes")
check(lw(charging: false, batteryLevel: -1), "locwatch unknown battery yes")
check(LocWatchCore.burstSeconds(lowPower: true) == 20, "locwatch low power burst 20")
check(LocWatchCore.burstSeconds(lowPower: false) == 45, "locwatch normal burst 45")

// App Group migration and LAN freshness gates.
let cfgStd = UserDefaults.standard
let cfgGrp = UserDefaults(suiteName: Config.appGroup)!
cfgGrp.removePersistentDomain(forName: Config.appGroup)
for k in ["relayHost", "clipCapMB", "f_keylog", "kb_shouldNotMigrate"] { cfgStd.removeObject(forKey: k) }
cfgStd.set("100.64.1.2", forKey: "relayHost")
cfgStd.set(2048, forKey: "clipCapMB")
cfgStd.set(true, forKey: "f_keylog")
cfgStd.set("skip-me", forKey: "kb_shouldNotMigrate")
Config.migrateIntoGroup()
check(cfgGrp.string(forKey: "relayHost") == "100.64.1.2", "migration copies relayHost")
check(cfgGrp.integer(forKey: "clipCapMB") == 2048, "migration copies clipCapMB")
check(cfgGrp.bool(forKey: "f_keylog") == true, "migration copies toggle")
check(cfgGrp.object(forKey: "kb_shouldNotMigrate") == nil, "migration skips kb_ prefix")
cfgStd.set("100.64.9.9", forKey: "relayHost")
Config.migrateIntoGroup()
check(cfgGrp.string(forKey: "relayHost") == "100.64.1.2", "second migration is a no-op")
print("migration gate: relayHost=\(cfgGrp.string(forKey: "relayHost") ?? "nil") clipCapMB=\(cfgGrp.integer(forKey: "clipCapMB")) toggle=\(cfgGrp.bool(forKey: "f_keylog"))")

cfgGrp.removePersistentDomain(forName: Config.appGroup)
Config.lanHost = "192.168.1.20"
let freshLan = Config.lanHostFresh
check(freshLan == "192.168.1.20", "fresh lanHost returned")
cfgGrp.set(Date().timeIntervalSince1970 - 90_000, forKey: "lanHostAt")
let staleLan = Config.lanHostFresh
check(staleLan == nil, "stale lanHost rejected")
print("ttl gate: fresh=\(freshLan ?? "nil") expired=\(staleLan ?? "nil")")

cfgGrp.removePersistentDomain(forName: Config.appGroup)
for k in ["relayHost", "clipCapMB", "f_keylog", "kb_shouldNotMigrate"] { cfgStd.removeObject(forKey: k) }
