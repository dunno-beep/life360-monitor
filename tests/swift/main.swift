import Foundation
import Network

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


// Transport state machine, dwell, localOnly outbox, chunking, and 429 backoff.
var now = 0.0
var savedModes: [TransportMode] = []
let ts = TransportState(fallbackEnabled: true, clock: { now }, persist: { savedModes.append($0) })
check(ts.recordProbe(ok: false, at: 1) == nil, "one probe failure does not degrade")
check(ts.recordProbe(ok: false, at: 10)?.to == .publicFallback, "two failures inside 90s degrade")
now = 20
check(ts.recordProbe(ok: true, at: 20) == nil, "one success does not promote")
check(ts.recordProbe(ok: true, at: 21) == nil, "two successes do not promote")
check(ts.recordProbe(ok: true, at: 22) == nil, "dwell blocks promotion before 15s")
now = 26
check(ts.recordProbe(ok: true, at: 26)?.to == .tailnet, "third success after dwell promotes")
check(ts.recordProbe(ok: false, at: 40) == nil, "dwell blocks re-degrade inside 15s")
check(savedModes == [.publicFallback, .tailnet], "mode transitions persisted once each")
let off = TransportState(fallbackEnabled: true, clock: { now })
check(off.setFallbackEnabled(false)?.to == .localOnly, "toggle off enters localOnly")
for _ in 0..<3 { off.enqueueOutbox() }
check(off.outboxCount == 3 && off.drainOutboxIfConnected() == 0 && off.outboxCount == 3, "localOnly grows outbox with zero loss")
let big = Data((0..<70000).map { UInt8($0 % 251) })
let chunks = TransportChunker.split(big)
check(chunks.count == 3 && chunks.allSatisfy { $0.data.count <= 32 * 1024 }, "payload above 32KB splits into chunks")
check(TransportChunker.reassemble(chunks) == big, "chunk reassembly is byte exact")
var backoff = RateLimitBackoff()
check([backoff.next(), backoff.next(), backoff.next(), backoff.next(), backoff.next()] == [5, 15, 45, 60, 60], "429 ladder walks 5 15 45 60 and holds")
let chk = TransportState(fallbackEnabled: true, clock: { now })
check(chk.recordProbe(ok: false, publicOk: false, at: 100)?.to == .localOnly, "both paths failing enters localOnly")
check(TransportPolicy().chunkBytes == 32768 && TransportPolicy().commandTimeout == 45, "policy constants match ladder")

// Fake-prober scripted checks (no network).
final class FakeProber: TransportProber {
    private var seq: [Bool]
    init(_ seq: [Bool]) { self.seq = seq }
    func probe() async -> Bool { seq.isEmpty ? false : seq.removeFirst() }
}

final class SpyTransportConnection: TransportConnection {
    var stateUpdateHandler: ((NWConnection.State) -> Void)?
    var started = false
    var cancelled = false
    func start(queue: DispatchQueue) { started = true }
    func cancel() { cancelled = true }
}

final class CountingProber: TransportProber {
    var calls = 0
    var result = true
    func probe() async -> Bool { calls += 1; return result }
}

struct DelayedProber: TransportProber {
    let delay: TimeInterval
    func probe() async -> Bool {
        let ns = UInt64(max(delay, 0) * 1_000_000_000)
        try? await Task.sleep(nanoseconds: ns)
        return true
    }
}
let sem = DispatchSemaphore(value: 0)
Task {
    let p1 = FakeProber([false, false])
    let s1 = TransportState(clock: { 0.0 })
    let f1 = await p1.probe(); check(!f1, "fake prober first failure expected")
    now = 1; _ = s1.recordProbe(ok: f1, at: 1)
    now = 2; let f2 = await p1.probe()
    check(s1.recordProbe(ok: f2, at: 2)?.to == .publicFallback, "fake prober 2 failures degrade")
    let p2 = FakeProber([false]); let s2 = TransportState(clock: { 0.0 })
    let f3 = await p2.probe()
    check(s2.recordProbe(ok: f3, at: 1) == nil, "fake prober 1 failure stays")
    let p3 = FakeProber([true, true, true]); let s3 = TransportState(initial: .publicFallback, clock: { 0.0 })
    let t1 = await p3.probe(); check(s3.recordProbe(ok: t1, at: 1) == nil, "fake prober 1 success stays")
    let t2 = await p3.probe(); check(s3.recordProbe(ok: t2, at: 2) == nil, "fake prober 2 successes stay")
    let t3 = await p3.probe(); check(s3.recordProbe(ok: t3, at: 20)?.to == .tailnet, "fake prober 3 successes promote")
    let p4 = FakeProber([false]); let s4 = TransportState(clock: { 0.0 })
    let f4 = await p4.probe(); _ = s4.recordProbe(ok: f4, at: 1)
    check(s4.recordProbe(ok: false, at: 2)?.to == .publicFallback, "timeout failures degrade")

    // Gap 1 corrections: injectable timeout, invalid port rejection, socket cancellation,
    // scheduler lifecycle, and lastProbe as the single status source.
    let defaultProbe = NWTransportProber(host: "127.0.0.1", port: 8080)
    check(defaultProbe.timeout == 5, "probe timeout defaults to 5s")
    let badPortConn = SpyTransportConnection()
    let badPortProbe = NWTransportProber(host: "127.0.0.1", port: 0, timeout: 0.05,
                                          connectionFactory: { _, _ in badPortConn })
    let badPortResult = await badPortProbe.probe()
    check(!badPortResult && !badPortConn.started, "invalid port fails probe without connecting")

    let readyConn = SpyTransportConnection()
    let readyProbe = NWTransportProber(host: "127.0.0.1", port: 1, timeout: 1,
                                       connectionFactory: { _, _ in readyConn })
    let readyTask = Task { await readyProbe.probe() }
    try? await Task.sleep(nanoseconds: 20_000_000)
    readyConn.stateUpdateHandler?(.ready)
    let readyResult = await readyTask.value
    check(readyResult && readyConn.cancelled, "socket cancelled after successful probe")

    let timedOutConn = SpyTransportConnection()
    let timedOutProbe = NWTransportProber(host: "127.0.0.1", port: 1, timeout: 0.05,
                                          connectionFactory: { _, _ in timedOutConn })
    let timedOutResult = await timedOutProbe.probe()
    check(!timedOutResult && timedOutConn.cancelled, "socket cancelled after timed out probe")

    let delayedState = TransportState(clock: { 0 })
    let delayedScheduler = TransportProbeScheduler(prober: DelayedProber(delay: 6),
                                                   state: delayedState, timeout: 5)
    await delayedScheduler.foreground()
    check(delayedState.lastProbe == false, "fake 6s probe counts as failure")
    delayedScheduler.background()

    let counting = CountingProber()
    let countState = TransportState(clock: { 0 })
    let countScheduler = TransportProbeScheduler(prober: counting, state: countState, timeout: 1)
    await countScheduler.foreground()
    check(counting.calls == 1, "foreground triggers exactly one immediate probe")
    check(countState.lastProbe == true, "status source reflects successful probe")
    countScheduler.background()
    let probesAfterBackground = counting.calls
    _ = await countScheduler.probeNow()
    check(counting.calls == probesAfterBackground, "no probe while suspended")
    counting.result = false
    await countScheduler.foreground()
    check(counting.calls == probesAfterBackground + 1 && countState.lastProbe == false,
          "status source reflects failed probe")
    countScheduler.background()

    let loopProber = CountingProber()
    let loopState = TransportState(clock: { 0 })
    let loopScheduler = TransportProbeScheduler(prober: loopProber, state: loopState, timeout: 1)
    await loopScheduler.foreground()
    check(loopScheduler.isScheduled && loopScheduler.scheduledInterval == 300,
          "foreground schedules next healthy probe")
    _ = loopState.switchNow()
    check(loopScheduler.scheduledInterval == 60, "mode change restarts probe interval")
    loopScheduler.background()
    check(!loopScheduler.isScheduled && loopScheduler.scheduledInterval == nil,
          "background cancels probe timer")
    sem.signal()
}
sem.wait()
print("swift transport tests passed: \(passed) checks")
