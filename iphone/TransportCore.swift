import Foundation
import Network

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

    let fileURL: URL
    let maxBytes: Int
    private(set) var pendingLines: [String] = []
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
        if let text = try? String(contentsOf: fileURL, encoding: .utf8), !text.isEmpty {
            pendingLines = text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        } else {
            pendingLines = []
        }
    }

    private func persist() {
        let text = pendingLines.isEmpty ? "" : pendingLines.joined(separator: "\n") + "\n"
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? text.write(to: fileURL, atomically: true, encoding: .utf8)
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
        persist()
        return id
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

enum TransportMode: String { case tailnet, publicFallback, localOnly }

struct TransportTransition: Equatable {
    let from: TransportMode
    let to: TransportMode
    let at: Double
    let latencyMs: Double?
}

struct TransportPolicy {
    let failWindow: Double = 90
    let probeDegraded: Double = 60
    let probeHealthy: Double = 300
    let dwell: Double = 15
    let failCount = 2
    let promoteCount = 3
    let commandTimeout: Double = 45
    let commandRetries = 2
    let chunkBytes = 32 * 1024
    let thumbnailBytes = 256 * 1024
}

final class TransportState {
    private let clock: () -> Double
    private let policy: TransportPolicy
    private let persist: ((TransportMode) -> Void)?
    private(set) var mode: TransportMode
    private var fallbackEnabled: Bool
    private var failures: [Double] = []
    private var successes = 0
    private var lastTransitionAt = -1e12
    private(set) var outboxCount = 0
    private(set) var lastProbe: Bool?
    var onTransition: ((TransportTransition) -> Void)?

    init(initial: TransportMode = .tailnet, fallbackEnabled: Bool = true,
         policy: TransportPolicy = TransportPolicy(), clock: @escaping () -> Double,
         persist: ((TransportMode) -> Void)? = nil) {
        self.clock = clock
        self.policy = policy
        self.fallbackEnabled = fallbackEnabled
        self.persist = persist
        self.mode = fallbackEnabled ? initial : .localOnly
    }

    var probeInterval: Double { mode == .tailnet ? policy.probeHealthy : policy.probeDegraded }

    func setFallbackEnabled(_ on: Bool) -> TransportTransition? {
        fallbackEnabled = on
        return on ? nil : force(.localOnly)
    }

    func recordProbe(ok: Bool, publicOk: Bool = true, latencyMs: Double? = nil,
                     at now: Double? = nil) -> TransportTransition? {
        let t = now ?? clock()
        lastProbe = ok
        if !fallbackEnabled { return activeTransition(to: .localOnly, at: t, latency: latencyMs) }
        if !ok && !publicOk { return activeTransition(to: .localOnly, at: t, latency: latencyMs) }
        if ok {
            failures.removeAll()
            successes += 1
            if mode != .tailnet && successes >= policy.promoteCount {
                return activeTransition(to: .tailnet, at: t, latency: latencyMs)
            }
            return nil
        }
        successes = 0
        failures.append(t)
        failures = failures.filter { t - $0 <= policy.failWindow }
        if mode == .tailnet && failures.count >= policy.failCount {
            return activeTransition(to: .publicFallback, at: t, latency: latencyMs)
        }
        return nil
    }

    func switchNow(at now: Double? = nil) -> TransportTransition? {
        guard fallbackEnabled else { return nil }
        return force(.publicFallback, at: now ?? clock())
    }

    func pinTailnet(at now: Double? = nil) -> TransportTransition? {
        return force(.tailnet, at: now ?? clock())
    }

    func enqueueOutbox() { outboxCount += 1 }

    @discardableResult
    func drainOutboxIfConnected() -> Int {
        guard mode != .localOnly else { return 0 }
        let n = outboxCount
        outboxCount = 0
        return n
    }

    private func activeTransition(to target: TransportMode, at now: Double, latency: Double?) -> TransportTransition? {
        guard target != mode else { return nil }
        if now - lastTransitionAt < policy.dwell { return nil }
        return force(target, at: now, latency: latency)
    }

    private func force(_ target: TransportMode, at now: Double? = nil, latency: Double? = nil) -> TransportTransition? {
        guard target != mode else { return nil }
        let t = now ?? clock()
        let from = mode
        mode = target
        lastTransitionAt = t
        failures.removeAll()
        successes = 0
        persist?(target)
        let transition = TransportTransition(from: from, to: target, at: t, latencyMs: latency)
        onTransition?(transition)
        return transition
    }
}

struct TransportChunk: Equatable { let seq: Int; let total: Int; let data: Data }

enum TransportChunker {
    static func split(_ data: Data, max: Int = 32 * 1024) -> [TransportChunk] {
        let size = Swift.max(max, 1)
        if data.isEmpty { return [TransportChunk(seq: 0, total: 1, data: Data())] }
        var out: [TransportChunk] = []
        var off = 0
        while off < data.count {
            let end = min(data.count, off + size)
            out.append(TransportChunk(seq: out.count, total: 0, data: data.subdata(in: off..<end)))
            off = end
        }
        return out.map { TransportChunk(seq: $0.seq, total: out.count, data: $0.data) }
    }

    static func reassemble(_ chunks: [TransportChunk]) -> Data? {
        guard let total = chunks.first?.total, total > 0, chunks.count == total else { return nil }
        let sorted = chunks.sorted { $0.seq < $1.seq }
        guard sorted.enumerated().allSatisfy({ $0.element.seq == $0.offset && $0.element.total == total }) else { return nil }
        var out = Data()
        for c in sorted { out.append(c.data) }
        return out
    }
}

struct RateLimitBackoff {
    private let steps: [Double] = [5, 15, 45, 60]
    private var idx = 0
    mutating func next() -> Double {
        let v = steps[min(idx, steps.count - 1)]
        if idx < steps.count - 1 { idx += 1 }
        return v
    }
    mutating func reset() { idx = 0 }
}


protocol TransportProber {
    func probe() async -> Bool
}

protocol TransportConnection: AnyObject {
    var stateUpdateHandler: ((NWConnection.State) -> Void)? { get set }
    func start(queue: DispatchQueue)
    func cancel()
}

extension NWConnection: TransportConnection {}

struct NWTransportProber: TransportProber {
    let host: String
    let port: UInt16
    let timeout: TimeInterval
    private let connectionFactory: (String, UInt16) -> TransportConnection?

    init(host: String, port: UInt16, timeout: TimeInterval = 5,
         connectionFactory: ((String, UInt16) -> TransportConnection?)? = nil) {
        self.host = host
        self.port = port
        self.timeout = timeout
        self.connectionFactory = connectionFactory ?? NWTransportProber.defaultConnection
    }

    private static func defaultConnection(_ host: String, _ port: UInt16) -> TransportConnection? {
        guard port != 0, let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        return NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
    }

    func probe() async -> Bool {
        guard port != 0, NWEndpoint.Port(rawValue: port) != nil,
              let conn = connectionFactory(host, port) else { return false }
        return await withCheckedContinuation { cont in
            let lock = NSLock()
            var finished = false
            func finish(_ ok: Bool) {
                lock.lock()
                if finished { lock.unlock(); return }
                finished = true
                lock.unlock()
                conn.cancel()
                cont.resume(returning: ok)
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .cancelled, .waiting: finish(false)
                default: break
                }
            }
            conn.start(queue: .global(qos: .utility))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { finish(false) }
        }
    }
}

struct TimeoutTransportProber: TransportProber {
    let inner: TransportProber
    let timeout: TimeInterval

    init(inner: TransportProber, timeout: TimeInterval = 5) {
        self.inner = inner
        self.timeout = timeout
    }

    func probe() async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { await inner.probe() }
            group.addTask {
                let ns = UInt64(max(timeout, 0) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }
}

final class TransportProbeScheduler {
    let state: TransportState
    let timeout: TimeInterval
    private let prober: TransportProber
    private let autoTimer: Bool
    private var timer: Timer?
    private var probeTask: Task<Bool, Never>?
    private var generation = 0
    private(set) var active = false
    private(set) var scheduledInterval: TimeInterval?
    var isScheduled: Bool { timer != nil }

    init(prober: TransportProber, state: TransportState, timeout: TimeInterval = 5, autoTimer: Bool = true) {
        self.prober = prober
        self.state = state
        self.timeout = timeout
        self.autoTimer = autoTimer
        state.onTransition = { [weak self] _ in self?.reschedule() }
    }

    deinit { timer?.invalidate() }

    func foreground() async {
        if active {
            if let probeTask { _ = await probeTask.value }
            return
        }
        active = true
        await startProbe()
    }

    func background() {
        active = false
        generation += 1
        probeTask?.cancel()
        probeTask = nil
        timer?.invalidate()
        timer = nil
        scheduledInterval = nil
    }

    @discardableResult
    func probeNow() async -> Bool {
        guard active else { return false }
        if let probeTask { return await probeTask.value }
        return await startProbe()
    }

    private func startProbe() async -> Bool {
        generation += 1
        let gen = generation
        let wrapped = TimeoutTransportProber(inner: prober, timeout: timeout)
        let task = Task { await wrapped.probe() }
        probeTask = task
        let ok = await task.value
        guard gen == generation else { return ok }
        probeTask = nil
        _ = state.recordProbe(ok: ok)
        if active {
            reschedule()
        } else {
            timer?.invalidate()
            timer = nil
            scheduledInterval = nil
        }
        return ok
    }

    private func reschedule() {
        timer?.invalidate()
        timer = nil
        scheduledInterval = nil
        guard active, autoTimer else { return }
        let interval = state.probeInterval
        scheduledInterval = interval
        let next = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            guard let self, self.active else { return }
            self.timer = nil
            self.scheduledInterval = nil
            Task { _ = await self.probeNow() }
        }
        timer = next
    }
}
