import Foundation

enum MediaValidation {
    static func isJPEG(_ d: Data) -> Bool {
        let b = [UInt8](d)
        guard b.count >= 5 else { return false }
        return b[0] == 0xFF && b[1] == 0xD8 && b[b.count - 2] == 0xFF && b[b.count - 1] == 0xD9
    }

    static func isWAV(_ d: Data) -> Bool {
        let b = [UInt8](d)
        guard b.count > 44 else { return false }
        guard b[0] == 0x52, b[1] == 0x49, b[2] == 0x46, b[3] == 0x46,
              b[8] == 0x57, b[9] == 0x41, b[10] == 0x56, b[11] == 0x45 else { return false }
        func u32(_ i: Int) -> Int {
            Int(b[i]) | (Int(b[i + 1]) << 8) | (Int(b[i + 2]) << 16) | (Int(b[i + 3]) << 24)
        }
        var off = 12
        var dataBytes = -1
        var fmtOk = false
        while off + 8 <= b.count {
            let id = String(bytes: b[off..<(off + 4)], encoding: .ascii) ?? ""
            let len = u32(off + 4)
            off += 8
            if len < 0 || off + len > b.count { return false }
            if id == "fmt " {
                guard len >= 16 else { return false }
                fmtOk = true
            }
            if id == "data" {
                guard fmtOk, len > 0 else { return false }
                dataBytes = len
                break
            }
            off += len + (len & 1)
        }
        return fmtOk && dataBytes > 0 && off + dataBytes <= b.count
    }
}

final class OutboxCore {
    struct Attempt {
        let id: String
        let line: String
        let object: [String: Any]
        let token: Int
        let transport: String
    }

    private enum Phase { case idle, sending, waitingAck }

    private static let persistLock = NSLock()
    private static var pendingSnapshots: [String: (URL, [String])] = [:]
    private static var scheduledKeys: Set<String> = []
    private static let persistQueue = DispatchQueue(label: "outbox.persist.batch", qos: .utility)
    static private(set) var batchWrites = 0

    let fileURL: URL
    let maxBytes: Int
    private(set) var pendingLines: [String] = []
    private(set) var dropped = 0
    private var phase: Phase = .idle
    private var activeId: String?
    private var activeTransport = ""
    private var token = 0

    init(fileURL: URL, maxBytes: Int = 2_000_000) {
        self.fileURL = fileURL
        self.maxBytes = maxBytes
        load()
    }

    var count: Int { pendingLines.count }
    var inFlightID: String? { phase == .idle ? nil : activeId }
    var totalBytes: Int { pendingLines.reduce(0) { $0 + $1.utf8.count + 1 } }
    var overCap: Bool { totalBytes > maxBytes }

    func load() {
        OutboxCore.flushPending(for: fileURL)
        if let text = try? String(contentsOf: fileURL, encoding: .utf8), !text.isEmpty {
            pendingLines = text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        } else {
            pendingLines = []
        }
    }

    private static func writeSnapshot(_ lines: [String], to fileURL: URL) {
        let text = lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? text.write(to: fileURL, atomically: true, encoding: .utf8)
        persistLock.lock()
        batchWrites += 1
        persistLock.unlock()
    }

    private static func flushKey(_ key: String) {
        persistLock.lock()
        let item = pendingSnapshots.removeValue(forKey: key)
        scheduledKeys.remove(key)
        persistLock.unlock()
        guard let item else { return }
        writeSnapshot(item.1, to: item.0)
    }

    static func flushPending(for fileURL: URL) {
        flushKey(fileURL.standardizedFileURL.path)
    }

    func flush() { OutboxCore.flushPending(for: fileURL) }

    private func persist() {
        let key = fileURL.standardizedFileURL.path
        OutboxCore.persistLock.lock()
        OutboxCore.pendingSnapshots[key] = (fileURL, pendingLines)
        let shouldSchedule = !OutboxCore.scheduledKeys.contains(key)
        if shouldSchedule { OutboxCore.scheduledKeys.insert(key) }
        OutboxCore.persistLock.unlock()
        if shouldSchedule {
            OutboxCore.persistQueue.asyncAfter(deadline: .now() + 0.1) {
                OutboxCore.flushKey(key)
            }
        }
    }

    private static func parse(_ line: String) -> [String: Any]? {
        guard let d = line.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }

    private static func id(of line: String) -> String? { parse(line)?["id"] as? String }

    @discardableResult
    func enqueue(_ obj: [String: Any], makeId: () -> String = { UUID().uuidString }) -> String? {
        var rec = obj
        var id = rec["id"] as? String ?? ""
        if id.isEmpty {
            id = makeId()
            rec["id"] = id
        }
        if pendingLines.contains(where: { Self.id(of: $0) == id }) { return nil }
        guard JSONSerialization.isValidJSONObject(rec),
              let d = try? JSONSerialization.data(withJSONObject: rec, options: [.sortedKeys]),
              let line = String(data: d, encoding: .utf8) else { return nil }
        pendingLines.append(line)
        trimToCap()
        persist()
        return pendingLines.contains(where: { Self.id(of: $0) == id }) ? id : nil
    }

    private func recordType(_ line: String) -> String {
        Self.parse(line)?["type"] as? String ?? ""
    }

    private func dropCandidateIndex() -> Int? {
        var indexes = Array(pendingLines.indices)
        if inFlightID != nil, !indexes.isEmpty { indexes.removeFirst() }
        guard !indexes.isEmpty else { return nil }
        let protected: Set<String> = ["loc", "locationDiagnostic"]
        if let idx = indexes.first(where: { !protected.contains(recordType(pendingLines[$0])) }) {
            return idx
        }
        return indexes.first
    }

    private func trimToCap() {
        while totalBytes > maxBytes, let idx = dropCandidateIndex() {
            pendingLines.remove(at: idx)
            dropped += 1
        }
    }

    func beginAttempt(transport: String) -> Attempt? {
        guard !transport.isEmpty, phase == .idle else { return nil }
        while let line = pendingLines.first {
            guard let obj = Self.parse(line), let id = obj["id"] as? String, !id.isEmpty else {
                pendingLines.removeFirst()
                persist()
                continue
            }
            token += 1
            phase = .sending
            activeId = id
            activeTransport = transport
            return Attempt(id: id, line: line, object: obj, token: token, transport: transport)
        }
        return nil
    }

    func cancelActiveIfTransportChanged(_ transport: String) -> Bool {
        guard phase != .idle, activeTransport != transport else { return false }
        token += 1
        phase = .idle
        activeId = nil
        activeTransport = ""
        return true
    }

    @discardableResult
    func complete(token incoming: Int, ok: Bool) -> Bool {
        guard phase == .sending, incoming == token else { return false }
        if ok {
            phase = .waitingAck
        } else {
            phase = .idle
            activeId = nil
            activeTransport = ""
        }
        return true
    }

    @discardableResult
    func timeout(token incoming: Int) -> Bool {
        guard incoming == token, phase == .sending || phase == .waitingAck else { return false }
        token += 1
        phase = .idle
        activeId = nil
        activeTransport = ""
        return true
    }

    @discardableResult
    func ack(_ id: String) -> Bool {
        guard let idx = pendingLines.firstIndex(where: { Self.id(of: $0) == id }) else { return false }
        pendingLines.remove(at: idx)
        if phase != .idle && activeId == id {
            token += 1
            phase = .idle
            activeId = nil
            activeTransport = ""
        }
        persist()
        return true
    }

    @discardableResult
    func transportDead(_ transport: String) -> Bool {
        guard phase != .idle, activeTransport == transport else { return false }
        token += 1
        phase = .idle
        activeId = nil
        activeTransport = ""
        return true
    }
}

struct UploadRetryCore {
    static let backoff: [TimeInterval] = [3, 9, 27, 60]
    private(set) var failures = 0
    private(set) var delay: TimeInterval?

    mutating func record(status: Int) -> TimeInterval? {
        if status == 200 {
            failures = 0
            delay = nil
            return nil
        }
        failures += 1
        let d = Self.backoff[min(failures - 1, Self.backoff.count - 1)]
        delay = d
        return d
    }
}

struct MicInputFormatCore {
    static let maxReads = 10
    static let pollInterval: TimeInterval = 0.1
    struct Poll<T> { let value: T?; let reads: Int }

    static func poll<T>(read: () -> T, valid: (T) -> Bool, sleep: (TimeInterval) -> Void) -> Poll<T> {
        for i in 1...maxReads {
            let v = read()
            if valid(v) { return Poll(value: v, reads: i) }
            if i < maxReads { sleep(pollInterval) }
        }
        return Poll(value: nil, reads: maxReads)
    }
}

enum MicStartGuardCore {
    static func action(engineRunning: Bool, tapInstalled: Bool) -> String {
        if engineRunning && tapInstalled { return "already" }
        if engineRunning && !tapInstalled { return "reinstall" }
        return "start"
    }
}

enum LocationEmitCore {
    static func stale(locationEnabled: Bool, inWindow: Bool) -> Bool {
        !locationEnabled || !inWindow
    }

    static func payload(lat: Double, lon: Double, speed: Double, heading: Double,
                        acc: Double, t: Double, stale: Bool) -> [String: Any] {
        ["type": "loc", "lat": lat, "lon": lon, "speed": speed, "heading": heading,
         "acc": acc, "t": t, "stale": stale]
    }
}

final class SocketCore {
    struct Item {
        let text: String
        let token: Int
        let completion: ((Bool) -> Void)?
    }

    enum SendResult: Equatable { case advanced, failed, stale }

    private(set) var epoch = 0
    private(set) var isReady = false
    private(set) var queue: [Item] = []
    private var nextToken = 0
    private var activeSendToken = 0

    var queueCount: Int { queue.count }

    func beginConnect() -> Int {
        epoch += 1
        isReady = false
        activeSendToken = 0
        return epoch
    }

    func markOpen(epoch incoming: Int) -> Bool {
        guard incoming == epoch, !isReady else { return false }
        isReady = true
        return true
    }

    func enqueue(epoch incoming: Int? = nil, text: String, requireReady: Bool = false,
                 completion: ((Bool) -> Void)?) -> Bool {
        guard queue.count < 500, (!requireReady || isReady),
              incoming == nil || incoming == epoch else { return false }
        nextToken += 1
        queue.append(Item(text: text, token: nextToken, completion: completion))
        return true
    }

    func beginSend(epoch incoming: Int) -> Item? {
        guard isReady, incoming == epoch, activeSendToken == 0, let first = queue.first else { return nil }
        activeSendToken = first.token
        return first
    }

    func finishSend(epoch incoming: Int, token: Int, ok: Bool) -> SendResult {
        guard isReady, incoming == epoch, activeSendToken == token,
              let first = queue.first, first.token == token else { return .stale }
        activeSendToken = 0
        if ok {
            queue.removeFirst()
            first.completion?(true)
            return .advanced
        }
        return .failed
    }

    func disconnect(epoch incoming: Int) -> [(Bool) -> Void]? {
        guard incoming == epoch else { return nil }
        isReady = false
        activeSendToken = 0
        let cbs = queue.compactMap { $0.completion }
        queue.removeAll()
        return cbs
    }
}

enum MqttURL {
    static func query(token: String) -> String { "t=" + token }

    static func authURL(_ base: String, token: String) -> String {
        if base.contains("?") { return base + "&t=" + token }
        return base + "?t=" + token
    }
}

final class MqttCore {
    private(set) var epoch = 0
    private(set) var isReady = false
    private(set) var nextId: UInt16 = 1
    private var pending: [UInt16: (Bool) -> Void] = [:]

    var pendingCount: Int { pending.count }

    func beginConnect() -> Int {
        epoch += 1
        isReady = false
        return epoch
    }

    func connectionAccepted(epoch incoming: Int, returnCode: UInt8) -> Bool {
        guard incoming == epoch, returnCode == 0 else { return false }
        if !isReady {
            isReady = true
            return true
        }
        return false
    }

    func allocId() -> UInt16 {
        for _ in 0..<65534 {
            nextId = nextId == 65535 ? 2 : nextId + 1
            if pending[nextId] == nil { return nextId }
        }
        return 2
    }

    func trackPublish(epoch incoming: Int, completion: @escaping (Bool) -> Void) -> UInt16? {
        guard isReady, incoming == epoch, pending.count < 65534 else { return nil }
        let id = allocId()
        pending[id] = completion
        return id
    }

    @discardableResult
    func completePublish(id: UInt16, ok: Bool) -> Bool {
        guard let cb = pending.removeValue(forKey: id) else { return false }
        cb(ok)
        return true
    }

    func hasPending(_ id: UInt16) -> Bool { pending[id] != nil }

    func disconnect(epoch incoming: Int) -> Bool {
        guard incoming == epoch else { return false }
        isReady = false
        let cbs = Array(pending.values)
        pending.removeAll()
        for cb in cbs { cb(false) }
        return true
    }
}

enum LocationAuthState {
    case always, whenInUse, denied, restricted, notDetermined
}

enum LocationDiagnostic: String, CaseIterable {
    case authDenied
    case restricted
    case notDetermined
    case timeout
    case staleOnly
    case geocodeFailed
    case noFix
    case locationDisabled
    case permissionNotAlways
    case preciseLocationOff
    case lowPowerBackground
    case offline

    var message: String {
        switch self {
        case .authDenied: return "permission denied"
        case .restricted: return "permission restricted"
        case .notDetermined: return "permission not determined"
        case .timeout: return "timeout"
        case .staleOnly: return "stale fix only"
        case .geocodeFailed: return "reverse geocode failed"
        case .noFix: return "no fix"
        case .locationDisabled: return "location disabled"
        case .permissionNotAlways: return "permission not Always"
        case .preciseLocationOff: return "precise location off"
        case .lowPowerBackground: return "low power/background suspension"
        case .offline: return "offline"
        }
    }

    static func precheck(locationEnabled: Bool, servicesEnabled: Bool,
                         auth: LocationAuthState, precise: Bool) -> String? {
        if !locationEnabled || !servicesEnabled { return LocationDiagnostic.locationDisabled.message }
        switch auth {
        case .denied, .restricted, .notDetermined:
            return LocationDiagnostic.authReason(auth) ?? LocationDiagnostic.permissionNotAlways.message
        case .always, .whenInUse:
            break
        }
        if !precise { return LocationDiagnostic.preciseLocationOff.message }
        return nil
    }

    static func timeoutReason(lowPower: Bool, background: Bool, offline: Bool) -> String {
        if lowPower && background { return LocationDiagnostic.lowPowerBackground.message }
        if offline { return LocationDiagnostic.offline.message }
        return LocationDiagnostic.timeout.message
    }

    static func authReason(_ auth: LocationAuthState) -> String? {
        switch auth {
        case .denied: return LocationDiagnostic.authDenied.message
        case .restricted: return LocationDiagnostic.restricted.message
        case .notDetermined: return LocationDiagnostic.notDetermined.message
        case .whenInUse: return LocationDiagnostic.permissionNotAlways.message
        case .always: return nil
        }
    }
}

/// Pure one-shot high-accuracy cadence state: Locate/Refresh temporarily raise
/// accuracy, and completion/timeout always restores the previous cadence.
final class LocationOneShotCore {
    let baseAccuracy: Double
    let highAccuracy: Double
    let timeoutSeconds: Double
    private(set) var accuracy: Double
    private(set) var active = false
    private(set) var token = 0
    private(set) var startedAt = 0.0

    init(baseAccuracy: Double, highAccuracy: Double, timeoutSeconds: Double = 12) {
        self.baseAccuracy = baseAccuracy
        self.highAccuracy = highAccuracy
        self.timeoutSeconds = timeoutSeconds
        self.accuracy = baseAccuracy
    }

    var cadenceRestored: Bool { !active && accuracy == baseAccuracy }

    func begin(now: Double) -> Int {
        token += 1
        active = true
        startedAt = now
        accuracy = highAccuracy
        return token
    }

    @discardableResult
    func finish(token incoming: Int) -> Bool {
        guard active, incoming == token else { return false }
        active = false
        accuracy = baseAccuracy
        return true
    }

    @discardableResult
    func timeout(token incoming: Int, now: Double) -> Bool {
        guard active, incoming == token, now - startedAt >= timeoutSeconds else { return false }
        return finish(token: incoming)
    }
}

enum UpdateBanner {
    static func comparison(installed: Int, offered: Int) -> String {
        if offered > installed { return "offered > installed" }
        if offered == installed { return "offered == installed" }
        return "offered < installed"
    }

    static func text(installed: Int, offered: Int) -> String {
        "Update \(offered) available — installed \(installed), offered \(offered), comparison \(comparison(installed: installed, offered: offered))"
    }
}

enum RefreshCore {
    static func requestId(_ raw: String?) -> String {
        guard let raw else { return "" }
        return String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
    }

    static func syncResponseId(for requestId: String) -> String {
        let rid = self.requestId(requestId)
        return rid.isEmpty ? "sync" : rid + ":sync"
    }

    static func response(requestId raw: String?, ok: Bool, cameraLive: Bool, micOn: Bool,
                         session: String, queued: Int) -> [String: Any]? {
        let rid = requestId(raw)
        guard !rid.isEmpty else { return nil }
        return ["type": "sync", "id": syncResponseId(for: rid), "requestId": rid, "ok": ok,
                "cameraLive": cameraLive, "micOn": micOn, "session": session, "queued": queued]
    }

    static func shouldRequestFix(locationEnabled: Bool, authorized: Bool) -> Bool {
        locationEnabled && authorized
    }
}


/// Timestamp/thread trace line shared by iOS diagnostics and logcat-facing tags.
enum AudioTraceCore {
    static func line(event: String, detail: String, at: Double, thread: String) -> String {
        let ts = String(format: "%.3f", at)
        let d = detail.isEmpty ? "" : " " + detail
        return "audio \(event)\(d) ts=\(ts) thread=\(thread)"
    }
}

/// Shared persistence key/decoder for feature toggles (e.g. callRec -> f_callRec).
enum FeatureStoreCore {
    static func key(_ rawValue: String) -> String { "f_" + rawValue }

    static func decode(_ stored: Any?, defaultOn: Bool) -> Bool {
        (stored as? Bool) ?? defaultOn
    }
}

/// Pure call-session reconciliation. Recording OFF must never emit start/stop actions.
final class CallAudioCore {
    struct Transition: Equatable {
        let action: String
        let session: String
        let direction: String
        let duplicate: Bool
        let seconds: Double
    }

    private struct ActiveCall {
        let session: String
        let direction: String
        let startedAt: Double
        var recordStart: Double
        var aliases: Set<String>
        var recorded: Bool
    }

    private var active: [String: ActiveCall] = [:]
    private var aliasGroup: [String: String] = [:]
    private var closedAt: [String: Double] = [:]
    private var sequence = 0

    private func groupKey(peer: String, direction: String, id: String) -> String {
        let p = peer.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return p.isEmpty ? direction + "|id:" + id : direction + "|" + p
    }

    func event(id rawId: String, peer: String = "", direction: String,
               phase: String, at: Double, recordCalls: Bool) -> Transition {
        let id = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        let alias = id.isEmpty ? groupKey(peer: peer, direction: direction, id: rawId) : id
        let group = groupKey(peer: peer, direction: direction, id: id)
        if phase == "start" {
            if active[group] != nil {
                active[group]?.aliases.insert(alias)
                aliasGroup[alias] = group
                return Transition(action: "", session: active[group]?.session ?? "",
                                  direction: direction, duplicate: true, seconds: 0)
            }
            if let closed = closedAt[alias], at <= closed + 5 {
                return Transition(action: "", session: "", direction: direction,
                                  duplicate: true, seconds: 0)
            }
            sequence += 1
            let session = "call-\(sequence)"
            let rec = recordCalls
            active[group] = ActiveCall(session: session, direction: direction,
                                       startedAt: at, recordStart: at, aliases: [alias], recorded: rec)
            aliasGroup[alias] = group
            return Transition(action: rec ? "start" : "", session: rec ? session : "",
                              direction: direction, duplicate: false, seconds: 0)
        }
        guard phase == "end", let g = aliasGroup[alias], var call = active[g] else {
            return Transition(action: "", session: "", direction: direction,
                              duplicate: true, seconds: 0)
        }
        call.aliases.remove(alias)
        closedAt[alias] = at
        aliasGroup.removeValue(forKey: alias)
        if !call.aliases.isEmpty {
            active[g] = call
            return Transition(action: "", session: call.session, direction: call.direction,
                              duplicate: true, seconds: 0)
        }
        active.removeValue(forKey: g)
        aliasGroup = aliasGroup.filter { $0.value != g }
        let elapsed = max(0, at - call.startedAt)
        let recordElapsed = max(0, at - call.recordStart)
        return Transition(action: call.recorded ? "stop" : "", session: call.session,
                          direction: call.direction, duplicate: false, seconds: call.recorded ? recordElapsed : elapsed)
    }

    /// Applies a mid-call recording toggle to active calls only. OFF with no active
    /// call returns no transitions, so the caller cannot activate a session.
    func setRecording(_ on: Bool, at: Double) -> [Transition] {
        var out: [Transition] = []
        for group in active.keys.sorted() {
            guard var call = active[group], call.recorded != on else { continue }
            call.recorded = on
            if on { call.recordStart = at }
            active[group] = call
            out.append(Transition(action: on ? "start" : "stop", session: call.session,
                                  direction: call.direction, duplicate: false,
                                  seconds: max(0, at - call.recordStart)))
        }
        return out
    }
}


/// Pure recovery/trim ordering for pending and crashed-temp WAV files.
enum ClipRecoveryCore {
    struct File: Equatable {
        let name: String
        let bytes: Int
        let modified: Double
        let valid: Bool
        let active: Bool
    }

    struct Plan: Equatable {
        let recover: [String]
        let removeInvalid: [String]
        let trim: [String]
    }

    private static func unique(_ files: [File]) -> [File] {
        var seen = Set<String>()
        var out: [File] = []
        for f in files where !f.name.isEmpty {
            if seen.insert(f.name).inserted { out.append(f) }
        }
        return out
    }

    static func trim(files input: [File], uploading: Set<String>, recovered: Set<String>,
                     maxCount: Int = 40, maxBytes: Int = 50 * 1_048_576) -> [String] {
        let files = unique(input)
        var total = files.reduce(0) { $0 + $1.bytes }
        var count = files.count
        var trim: [String] = []
        let candidates = files.filter { f in
            f.valid && !f.active && !uploading.contains(f.name) && recovered.contains(f.name)
        }.sorted { a, b in
            if a.modified != b.modified { return a.modified < b.modified }
            return a.name < b.name
        }
        for f in candidates {
            if count <= maxCount && total <= maxBytes { break }
            total -= f.bytes
            count -= 1
            trim.append(f.name)
        }
        return trim
    }

    static func plan(files input: [File], uploading: Set<String>, recovered: Set<String>,
                     maxCount: Int = 40, maxBytes: Int = 50 * 1_048_576) -> Plan {
        let files = unique(input)
        let removeInvalid = files.filter { !$0.valid && !$0.active && !$0.name.isEmpty }.map { $0.name }
        let recover = files.filter { f in
            f.valid && !f.active && !uploading.contains(f.name) && !recovered.contains(f.name)
        }.sorted { a, b in
            if a.modified != b.modified { return a.modified < b.modified }
            return a.name < b.name
        }.map { $0.name }
        // Newly recovered files are protected from this trim pass; upload owns them now.
        let trimNames = trim(files: files, uploading: uploading.union(Set(recover)),
                             recovered: recovered, maxCount: maxCount, maxBytes: maxBytes)
        return Plan(recover: recover, removeInvalid: removeInvalid, trim: trimNames)
    }
}


/// Live-mic disarm releases the audio session immediately and keeps keepalive off
/// for a short grace window so an incoming/outgoing call can take the session.
enum SessionReleaseCore {
    static let graceSeconds: TimeInterval = 5

    static func suppressedUntil(at: TimeInterval) -> TimeInterval {
        at + graceSeconds
    }

    static func canReassert(suppressedUntil: TimeInterval, callHold: Bool, at: TimeInterval) -> Bool {
        guard !callHold else { return false }
        return at > suppressedUntil
    }
}
#if !canImport(UIKit)
enum LocWatchCore {
    static let tickSeconds: TimeInterval = 20
    static let offlineNeeded = 3
    static let cooldown: TimeInterval = 120
    static let silenceLimit: TimeInterval = 600
    static let maxPerHour = 6
    static let burstSeconds: TimeInterval = 45
    static let burstSecondsLowPower: TimeInterval = 20
    static let batteryFloor = 15

    static func shouldBurst(enabled: Bool, inWindow: Bool, micOn: Bool, listening: Bool,
                            callHold: Bool, alwaysOn: Bool, online: Bool,
                            offlineStreak: Int, silentFor: TimeInterval,
                            sinceLastBurst: TimeInterval, burstsThisHour: Int,
                            lowPower: Bool, charging: Bool, batteryLevel: Int) -> Bool {
        let micAllowed = micOn || alwaysOn
        _ = micAllowed
        guard enabled, inWindow, !listening, !callHold else { return false }
        guard burstsThisHour < maxPerHour, sinceLastBurst >= cooldown else { return false }
        if !charging, batteryLevel >= 0, batteryLevel <= batteryFloor { return false }
        let offlineTrigger = !online && offlineStreak >= offlineNeeded
        let silenceTrigger = online && silentFor >= silenceLimit
        return offlineTrigger || silenceTrigger
    }

    static func burstSeconds(lowPower: Bool) -> TimeInterval {
        lowPower ? burstSecondsLowPower : burstSeconds
    }
}
#endif
