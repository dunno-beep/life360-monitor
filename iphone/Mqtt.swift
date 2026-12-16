import Foundation

final class Mqtt {
    static let shared = Mqtt()

    var onPayload: ((String) -> Void)?
    var onUp: (() -> Void)?

    private var task: URLSessionWebSocketTask?
    private var timer: DispatchSourceTimer?
    private let rlock = NSLock()
    private var _ready = false
    private var ready: Bool {
        get { rlock.lock(); defer { rlock.unlock() }; return _ready }
        set { rlock.lock(); _ready = newValue; rlock.unlock() }
    }
    var isReady: Bool { ready }
    private var connecting = false
    private var backoff: TimeInterval = 3
    private var nextId: UInt16 = 1
    private var pendingPub: [UInt16: (Bool) -> Void] = [:]
    private let q = DispatchQueue(label: "mqtt")
    private let cid = "l360ios" + String(UUID().uuidString.prefix(8))

    func start() { q.async { if self.task == nil { self.connect() } } }

    private func connect() {
        guard !connecting else { return }
        connecting = true
        ready = false
        var c = URLComponents()
        c.scheme = "wss"
        c.host = Config.brokerHost
        c.port = Config.brokerPort
        c.path = Config.brokerPath
        guard let u = c.url else { connecting = false; return }
        var r = URLRequest(url: u)
        r.setValue("mqtt", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        let t = URLSession.shared.webSocketTask(with: r)
        task = t
        t.resume()
        t.send(.data(connectPacket())) { [weak self] err in
            guard let self, err != nil else { return }
            self.q.async { guard self.task === t else { return }; self.teardown(reconnect: true) }
        }
        listen(t)
        arm()
    }

    private func arm() {
        timer?.cancel()
        let d = DispatchSource.makeTimerSource(queue: q)
        d.schedule(deadline: .now() + 25, repeating: 25)
        d.setEventHandler { [weak self] in
            guard let self else { return }
            if self.ready, let t = self.task {
                t.send(.data(Data([0xC0, 0x00]))) { _ in }
            } else {
                self.teardown(reconnect: true)
            }
        }
        d.resume()
        timer = d
    }

    private func teardown(reconnect: Bool) {
        ready = false
        timer?.cancel(); timer = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        connecting = false
        let pending = pendingPub
        pendingPub.removeAll()
        for (_, cb) in pending { cb(false) }
        guard reconnect else { return }
        let wait = backoff
        backoff = min(max(backoff * 2, 3), 60)
        q.asyncAfter(deadline: .now() + wait) { [weak self] in self?.connect() }
    }

    private func listen(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] res in
            guard let self else { return }
            self.q.async {
                guard self.task === t else { return }
                switch res {
                case .failure:
                    self.teardown(reconnect: true)
                case .success(let msg):
                    if case .data(let d) = msg { self.parse(d) }
                    else if case .string(let s) = msg, let d = s.data(using: .isoLatin1) { self.parse(d) }
                    guard self.task === t else { return }
                    self.listen(t)
                }
            }
        }
    }

    private func parse(_ d: Data) {
        guard d.count >= 2 else { return }
        let type = d[0] >> 4
        let qos = (d[0] >> 1) & 0x03
        var i = 1, mult = 1, len = 0
        while i < d.count {
            let b = Int(d[i]); i += 1
            len += (b & 127) * mult
            if b & 128 == 0 { break }
            mult *= 128
        }
        let end = min(d.count, i + len)
        guard i <= end else { return }
        let body = d.subdata(in: i..<end)
        if type == 2 {
            guard body.count >= 2, body[1] == 0 else { teardown(reconnect: true); return }
            if !ready {
                ready = true
                connecting = false
                backoff = 3
                task?.send(.data(subPacket(Config.downTopic))) { _ in }
                onUp?()
            }
            return
        }
        if type == 4 {
            guard body.count >= 2 else { return }
            let id = UInt16(body[0]) << 8 | UInt16(body[1])
            if let cb = pendingPub.removeValue(forKey: id) { cb(true) }
            return
        }
        if type == 3 {
            guard body.count > 2 else { return }
            let tl = Int(body[0]) << 8 | Int(body[1])
            let skip = qos > 0 ? 2 : 0
            guard body.count > 2 + tl + skip else { return }
            if qos == 1 {
                let pid = UInt16(body[2 + tl]) << 8 | UInt16(body[3 + tl])
                task?.send(.data(frame(4, 0, Data([UInt8(pid >> 8), UInt8(pid & 0xFF)])))) { _ in }
            }
            let payload = body.subdata(in: (2 + tl + skip)..<body.count)
            if let s = String(data: payload, encoding: .utf8) { onPayload?(s) }
        }
    }

    func publish(_ text: String) {
        q.async {
            guard self.ready, let t = self.task else { return }
            t.send(.data(self.pubPacket(topic: Config.upTopic, payload: Data(text.utf8), id: nil))) { _ in }
        }
    }

    func publishData(_ d: Data) {
        q.async {
            guard self.ready, let t = self.task else { return }
            t.send(.data(self.pubPacket(topic: Config.binTopic, payload: d, id: nil))) { _ in }
        }
    }

    func publishTracked(_ text: String, completion: @escaping (Bool) -> Void) {
        q.async {
            guard self.ready, let t = self.task else { completion(false); return }
            let id = self.allocId()
            self.pendingPub[id] = completion
            let pkt = self.pubPacket(topic: Config.upTopic, payload: Data(text.utf8), id: id)
            t.send(.data(pkt)) { [weak self] err in
                guard let self, err != nil else { return }
                self.q.async {
                    if let cb = self.pendingPub.removeValue(forKey: id) { cb(false) }
                    guard self.task === t else { return }
                    self.teardown(reconnect: true)
                }
            }
            self.q.asyncAfter(deadline: .now() + 30) { [weak self] in
                guard let self, let cb = self.pendingPub.removeValue(forKey: id) else { return }
                cb(false)
                self.teardown(reconnect: true)
            }
        }
    }

    private func allocId() -> UInt16 {
        for _ in 0..<65534 {
            nextId = nextId == 65535 ? 2 : nextId + 1
            if pendingPub[nextId] == nil { return nextId }
        }
        return 2
    }

    private func str(_ s: String) -> Data {
        let b = Data(s.utf8)
        var d = Data([UInt8(b.count >> 8), UInt8(b.count & 0xFF)])
        d.append(b)
        return d
    }

    private func rl(_ n: Int) -> Data {
        var x = n
        var out = Data()
        repeat {
            var b = UInt8(x % 128)
            x /= 128
            if x > 0 { b |= 0x80 }
            out.append(b)
        } while x > 0
        return out
    }

    private func frame(_ t: UInt8, _ f: UInt8, _ body: Data) -> Data {
        var d = Data([(t << 4) | f])
        d.append(rl(body.count))
        d.append(body)
        return d
    }

    private func connectPacket() -> Data {
        var b = str("MQTT")
        b.append(4)
        b.append(0x02)
        b.append(contentsOf: [0, 60])
        b.append(str(cid))
        return frame(1, 0, b)
    }

    private func subPacket(_ topic: String) -> Data {
        var b = Data([0x00, 0x01])
        b.append(str(topic))
        b.append(0x00)
        return frame(8, 2, b)
    }

    private func pubPacket(topic: String, payload: Data, id: UInt16?) -> Data {
        var b = str(topic)
        var flags: UInt8 = 0
        if let id {
            flags = 0x02
            b.append(UInt8(id >> 8))
            b.append(UInt8(id & 0xFF))
        }
        b.append(payload)
        return frame(3, flags, b)
    }
}
