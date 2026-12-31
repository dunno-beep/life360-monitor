import Foundation
import CryptoKit

struct MqttPacket: Equatable {
    let type: UInt8
    let flags: UInt8
    let body: Data
}

enum MqttCodec {
    static func encodeLength(_ n: Int) -> Data {
        var x = max(0, n)
        var out = Data()
        repeat {
            var b = UInt8(x % 128)
            x /= 128
            if x > 0 { b |= 0x80 }
            out.append(b)
        } while x > 0
        return out
    }

    static func packet(type: UInt8, flags: UInt8 = 0, body: Data = Data()) -> Data {
        var out = Data([(type << 4) | (flags & 0x0f)])
        out.append(encodeLength(body.count))
        out.append(body)
        return out
    }

    static func string(_ s: String) -> Data {
        let b = Data(s.utf8)
        var out = Data([UInt8((b.count >> 8) & 0xff), UInt8(b.count & 0xff)])
        out.append(b)
        return out
    }

    static func connect(clientId: String, keepAlive: UInt16 = 30) -> Data {
        var b = string("MQTT")
        b.append(contentsOf: [4, 0x02, UInt8((keepAlive >> 8) & 0xff), UInt8(keepAlive & 0xff)])
        b.append(string(clientId))
        return packet(type: 1, body: b)
    }

    static func subscribe(packetId: UInt16, topic: String) -> Data {
        var b = Data([UInt8((packetId >> 8) & 0xff), UInt8(packetId & 0xff)])
        b.append(string(topic))
        b.append(0)
        return packet(type: 8, flags: 2, body: b)
    }

    static func publish(topic: String, payload: Data) -> Data {
        var b = string(topic)
        b.append(payload)
        return packet(type: 3, body: b)
    }

    static func puback(packetId: UInt16) -> Data {
        packet(type: 4, body: Data([UInt8((packetId >> 8) & 0xff), UInt8(packetId & 0xff)]))
    }

    static func pingreq() -> Data { packet(type: 12) }

    static func parse(_ buffer: inout Data) -> [MqttPacket] {
        var out: [MqttPacket] = []
        while buffer.count >= 2 {
            var mult = 1, len = 0, idx = 1, used = 0, done = false
            while idx < buffer.count && used < 4 {
                let b = Int(buffer[buffer.startIndex + idx])
                idx += 1; used += 1
                len += (b & 0x7f) * mult
                if b & 0x80 == 0 { done = true; break }
                mult *= 128
            }
            if !done { return out }
            let total = idx + len
            if total > 16 * 1024 * 1024 {
                buffer.removeAll(keepingCapacity: true)
                return out
            }
            if buffer.count < total { return out }
            let first = buffer[buffer.startIndex]
            let type = first >> 4
            let flags = first & 0x0f
            let bodyStart = buffer.index(buffer.startIndex, offsetBy: idx)
            let end = buffer.index(buffer.startIndex, offsetBy: total)
            let body = Data(buffer[bodyStart..<end])
            out.append(MqttPacket(type: type, flags: flags, body: body))
            buffer.removeFirst(total)
        }
        return out
    }

    static func topicAndPayload(_ packet: MqttPacket) -> (topic: String, payload: Data, packetId: UInt16?)? {
        guard packet.type == 3, packet.body.count >= 2 else { return nil }
        let b = packet.body
        let tl = (Int(b[b.startIndex]) << 8) | Int(b[b.startIndex + 1])
        let qos = (packet.flags >> 1) & 0x03
        var pos = 2
        guard pos + tl <= b.count else { return nil }
        guard let topic = String(data: b.subdata(in: pos..<(pos + tl)), encoding: .utf8) else { return nil }
        pos += tl
        var pid: UInt16?
        if qos > 0 {
            guard pos + 2 <= b.count else { return nil }
            pid = UInt16(b[b.startIndex + pos]) << 8 | UInt16(b[b.startIndex + pos + 1])
            pos += 2
        }
        return (topic, b.subdata(in: pos..<b.count), pid)
    }

    static func packetId(_ body: Data) -> UInt16? {
        guard body.count >= 2 else { return nil }
        return UInt16(body[body.startIndex]) << 8 | UInt16(body[body.startIndex + 1])
    }
}

final class MQTTTransport: NSObject, ManagedTransport, URLSessionWebSocketDelegate {
    let url: URL
    let token: String
    let policy: ReconnectPolicy
    let upTopic: String
    let downTopic: String
    var onReceive: ((Data) -> Void)?
    var onStateChange: ((Bool) -> Void)?

    private let q = DispatchQueue(label: "sync2.transport.mqtt")
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var pingTimer: DispatchSourceTimer?
    private var reconnectWork: DispatchWorkItem?
    private var attempts = 0
    private var stopped = true
    private var ready = false
    private var rx = Data()
    private var awaitingConnack = false
    private var awaitingSuback = false
    private let clientId = "sync2-" + String(UUID().uuidString.prefix(10)).lowercased()

    var isUp: Bool {
        lock.lock(); defer { lock.unlock() }
        return ready
    }

    init(url: URL, token: String, policy: ReconnectPolicy = ReconnectPolicy()) {
        self.url = url
        self.token = token
        self.policy = policy
        let hash = SHA256.hash(data: Data(token.utf8))
        let ns = hash.prefix(12).map { String(format: "%02x", $0) }.joined()
        self.upTopic = "sync2/\(ns)/up"
        self.downTopic = "sync2/\(ns)/down"
    }

    func connect() {
        q.async {
            guard self.stopped else { return }
            self.stopped = false
            self.attempts = 0
            self.open()
        }
    }

    func disconnect() {
        q.async {
            self.stopped = true
            self.reconnectWork?.cancel(); self.reconnectWork = nil
            self.pingTimer?.cancel(); self.pingTimer = nil
            self.session?.invalidateAndCancel(); self.session = nil
            self.task?.cancel(with: .goingAway, reason: nil); self.task = nil
            self.rx.removeAll(keepingCapacity: true)
            self.awaitingConnack = false
            self.awaitingSuback = false
            self.setReady(false)
        }
    }

    func send(_ data: Data) {
        q.async {
            guard self.ready, let t = self.task else { return }
            t.send(.data(MqttCodec.publish(topic: self.upTopic, payload: data))) { err in
                if let err {
                    Diag.shared.log("transport failed kind=mqtt reason=send error=\(err.localizedDescription)")
                }
            }
        }
    }

    private func setReady(_ value: Bool) {
        lock.lock()
        let changed = ready != value
        ready = value
        lock.unlock()
        if changed { onStateChange?(value) }
    }

    private func open() {
        guard !stopped, task == nil else { return }
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var items = comps?.queryItems ?? []
        items.append(URLQueryItem(name: "t", value: token))
        comps?.queryItems = items
        guard let finalURL = comps?.url else { failCurrent(reason: "invalid url"); return }
        var req = URLRequest(url: finalURL)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let s = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        session = s
        let t = s.webSocketTask(with: req)
        task = t
        t.resume()
        listen(t)
    }

    private func sendConnect(_ t: URLSessionWebSocketTask) {
        guard task === t, !awaitingConnack, !awaitingSuback, !ready else { return }
        awaitingConnack = true
        t.send(.data(MqttCodec.connect(clientId: clientId))) { [weak self] err in
            guard let err else { return }
            self?.q.async { self?.failed(t, reason: "connect send error=\(err.localizedDescription)") }
        }
    }

    private func listen(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self else { return }
            self.q.async {
                guard self.task === t else { return }
                switch result {
                case .success(let msg):
                    switch msg {
                    case .data(let d): self.ingest(d, t)
                    case .string(let s): self.ingest(Data(s.utf8), t)
                    @unknown default: break
                    }
                    self.listen(t)
                case .failure(let error):
                    self.failed(t, reason: "read error=\(error.localizedDescription)")
                }
            }
        }
    }

    private func ingest(_ data: Data, _ t: URLSessionWebSocketTask) {
        rx.append(data)
        let packets = MqttCodec.parse(&rx)
        for p in packets { handle(p, t) }
    }

    private func handle(_ p: MqttPacket, _ t: URLSessionWebSocketTask) {
        switch p.type {
        case 2:
            guard p.body.count >= 2 else { failed(t, reason: "bad connack"); return }
            let code = Int(p.body[p.body.startIndex + 1])
            guard code == 0 else { failed(t, reason: "connack refused code=\(code)"); return }
            awaitingConnack = false
            guard !ready, !awaitingSuback else { return }
            awaitingSuback = true
            t.send(.data(MqttCodec.subscribe(packetId: 1, topic: downTopic))) { [weak self] err in
                guard let err else { return }
                self?.q.async { self?.failed(t, reason: "subscribe send error=\(err.localizedDescription)") }
            }
        case 9:
            guard awaitingSuback, p.body.count >= 3 else { failed(t, reason: "bad suback"); return }
            let bad = p.body.dropFirst(2).contains(0x80)
            awaitingSuback = false
            guard !bad else { failed(t, reason: "suback refused"); return }
            attempts = 0
            setReady(true)
            schedulePing(t)
        case 3:
            if let tp = MqttCodec.topicAndPayload(p) {
                if tp.topic == downTopic { onReceive?(tp.payload) }
                if let pid = tp.packetId {
                    t.send(.data(MqttCodec.puback(packetId: pid))) { _ in }
                }
            }
        default:
            break
        }
    }

    private func schedulePing(_ t: URLSessionWebSocketTask) {
        pingTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: q)
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in
            guard let self, self.ready, self.task === t else { return }
            t.send(.data(MqttCodec.pingreq())) { [weak self] err in
                guard let err else { return }
                self?.q.async { self?.failed(t, reason: "ping error=\(err.localizedDescription)") }
            }
        }
        timer.resume()
        pingTimer = timer
    }

    private func logFailure(_ t: URLSessionWebSocketTask, reason: String) {
        var line = "transport failed kind=mqtt reason=\(reason)"
        if let http = t.response as? HTTPURLResponse {
            line += " httpStatus=\(http.statusCode)"
        }
        Diag.shared.log(line)
    }

    private func failed(_ t: URLSessionWebSocketTask, reason: String = "unknown") {
        guard task === t else { return }
        logFailure(t, reason: reason)
        task = nil
        pingTimer?.cancel(); pingTimer = nil
        session?.invalidateAndCancel(); session = nil
        rx.removeAll(keepingCapacity: true)
        awaitingConnack = false
        awaitingSuback = false
        setReady(false)
        scheduleReconnect()
    }

    private func failCurrent(reason: String) {
        Diag.shared.log("transport failed kind=mqtt reason=\(reason)")
        setReady(false)
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard !stopped else { return }
        reconnectWork?.cancel()
        let next = attempts + 1
        guard let delay = policy.jitteredDelay(forAttempt: next) else {
            stopped = true
            return
        }
        attempts = next
        let w = DispatchWorkItem { [weak self] in self?.open() }
        reconnectWork = w
        q.asyncAfter(deadline: .now() + delay, execute: w)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        q.async {
            guard self.task === webSocketTask else { return }
            self.sendConnect(webSocketTask)
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let text = reason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        q.async {
            self.failed(webSocketTask, reason: "close code=\(closeCode.rawValue) reason=\(text)")
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let ws = task as? URLSessionWebSocketTask else { return }
        q.async {
            guard self.task === ws, !self.stopped else { return }
            let reason = error.map { "didComplete error=\($0.localizedDescription)" } ?? "didComplete"
            self.failed(ws, reason: reason)
        }
    }
}
