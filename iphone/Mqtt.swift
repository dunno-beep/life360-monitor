import Foundation

final class Mqtt: NSObject, URLSessionWebSocketDelegate {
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
    private let state = MqttCore()
    private var epoch = 0
    private var connecting = false
    private var sentConnect = false
    private var awaitingSub = false
    private var backoff: TimeInterval = 3
    private var rx = Data()
    private let q = DispatchQueue(label: "mqtt")
    private let cid = "l360ios" + String(UUID().uuidString.prefix(8))
    private lazy var session: URLSession = URLSession(configuration: .default, delegate: self, delegateQueue: nil)

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocolName: String?) {
        q.async {
            guard self.task === webSocketTask else { return }
            self.sendConnect(webSocketTask)
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        q.async {
            guard self.task === webSocketTask else { return }
            self.teardown(reconnect: true)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let ws = task as? URLSessionWebSocketTask else { return }
        q.async {
            guard self.task === ws else { return }
            self.teardown(reconnect: true)
        }
    }

    func start() { q.async { if self.task == nil { self.connect() } } }

    func restart() { q.async { self.teardown(reconnect: true) } }

    private func connect() {
        guard !connecting else { return }
        connecting = true
        ready = false
        rx.removeAll(keepingCapacity: true)
        epoch = state.beginConnect()
        sentConnect = false
        awaitingSub = false
        let external = Settings.shared.isOn(.externalBroker)
        let embeddedHost = Tailnet.up ? Config.host : (Config.lanHostFresh ?? Config.host)
        let scheme = external ? "wss" : "ws"
        let host = external ? Config.brokerHost : embeddedHost
        let port = external ? Config.brokerPort : Config.relayPort
        let path = external ? Config.brokerPath : "/mqtt"
        let base = "\(scheme)://\(host):\(port)\(path)"
        let urlString = external ? base : MqttURL.authURL(base, token: Config.viewer)
        guard let u = URL(string: urlString) else { connecting = false; return }
        Diag.log("mqtt connect \(host):\(port)\(path)")
        let t = session.webSocketTask(with: u, protocols: ["mqtt"])
        task = t
        t.resume()
        listen(t)
        arm()
    }

    private func sendConnect(_ t: URLSessionWebSocketTask) {
        guard task === t, !sentConnect else { return }
        sentConnect = true
        Diag.log("mqtt open")
        let e = epoch
        t.send(.data(connectPacket())) { [weak self] err in
            guard let self, err != nil else { return }
            self.q.async {
                guard self.task === t, self.epoch == e else { return }
                self.teardown(reconnect: true)
            }
        }
    }

    private func arm() {
        timer?.cancel()
        let d = DispatchSource.makeTimerSource(queue: q)
        d.schedule(deadline: .now() + 25, repeating: 25)
        d.setEventHandler { [weak self] in
            guard let self else { return }
            if self.ready, let t = self.task {
                let e = self.epoch
                t.send(.data(Data([0xC0, 0x00]))) { [weak self] err in
                    guard let self, err != nil else { return }
                    self.q.async {
                        guard self.task === t, self.epoch == e else { return }
                        self.teardown(reconnect: true)
                    }
                }
            } else {
                self.teardown(reconnect: true)
            }
        }
        d.resume()
        timer = d
    }

    private func teardown(reconnect: Bool) {
        _ = state.disconnect(epoch: epoch)
        ready = false
        timer?.cancel(); timer = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        connecting = false
        sentConnect = false
        awaitingSub = false
        rx.removeAll(keepingCapacity: true)
        Diag.log("mqtt down")
        Outbox.shared.transportDead("mqtt")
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
                    if case .data(let d) = msg { self.ingest(d) }
                    else if case .string(let s) = msg, let d = s.data(using: .isoLatin1) { self.ingest(d) }
                    guard self.task === t else { return }
                    self.listen(t)
                }
            }
        }
    }

    private func ingest(_ d: Data) {
        rx.append(d)
        while true {
            guard rx.count >= 2 else { return }
            var mult = 1, len = 0, idx = 1, used = 0, done = false
            while idx < rx.count && used < 4 {
                let b = Int(rx[idx]); idx += 1; used += 1
                len += (b & 127) * mult
                if (b & 128) == 0 { done = true; break }
                mult *= 128
            }
            if !done {
                if used >= 4 { rx.removeAll(keepingCapacity: true) }
                return
            }
            let total = idx + len
            if total > 1_048_576 { rx.removeAll(keepingCapacity: true); return }
            guard rx.count >= total else { return }
            let packet = rx.subdata(in: 0..<total)
            rx.removeFirst(total)
            parsePacket(packet)
        }
    }

    private func parsePacket(_ d: Data) {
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
            guard body.count >= 2 else { teardown(reconnect: true); return }
            if body[1] != 0 { teardown(reconnect: true); return }
            let first = state.connectionAccepted(epoch: epoch, returnCode: body[1])
            if first {
                backoff = 3
                awaitingSub = true
                guard let t = task else { teardown(reconnect: true); return }
                let e = epoch
                t.send(.data(subPacket(Config.downTopic))) { [weak self] err in
                    guard let self, err != nil else { return }
                    self.q.async {
                        guard self.task === t, self.epoch == e else { return }
                        self.teardown(reconnect: true)
                    }
                }
                q.asyncAfter(deadline: .now() + 10) { [weak self] in
                    guard let self else { return }
                    guard self.epoch == e, self.awaitingSub, self.task === t else { return }
                    self.awaitingSub = false
                    self.teardown(reconnect: true)
                }
            }
            return
        }
        if type == 9 {
            guard awaitingSub else { return }
            guard body.count >= 3 else { awaitingSub = false; teardown(reconnect: true); return }
            for i in 2..<body.count where body[i] == 0x80 {
                awaitingSub = false
                teardown(reconnect: true)
                return
            }
            awaitingSub = false
            ready = state.isReady
            if ready {
                backoff = 3
                Diag.log("mqtt ready")
                onUp?()
            } else {
                teardown(reconnect: true)
            }
            return
        }
        if type == 4 {
            guard body.count >= 2 else { return }
            let id = UInt16(body[0]) << 8 | UInt16(body[1])
            _ = state.completePublish(id: id, ok: true)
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
            guard self.ready, self.state.isReady, let t = self.task else { return }
            t.send(.data(self.pubPacket(topic: Config.upTopic, payload: Data(text.utf8), id: nil))) { _ in }
        }
    }

    func publishData(_ d: Data) {
        q.async {
            guard self.ready, self.state.isReady, let t = self.task,
                  let sealed = Crypto.sealBinary(d) else { return }
            t.send(.data(self.pubPacket(topic: Config.binTopic, payload: sealed, id: nil))) { _ in }
        }
    }

    func publishTracked(_ text: String, completion: @escaping (Bool) -> Void) {
        q.async {
            guard self.ready, self.state.isReady, let t = self.task else { completion(false); return }
            let e = self.epoch
            guard let id = self.state.trackPublish(epoch: e, completion: completion) else {
                completion(false); return
            }
            let pkt = self.pubPacket(topic: Config.upTopic, payload: Data(text.utf8), id: id)
            t.send(.data(pkt)) { [weak self] err in
                guard let self, err != nil else { return }
                self.q.async {
                    guard self.task === t, self.epoch == e else { return }
                    _ = self.state.completePublish(id: id, ok: false)
                    self.teardown(reconnect: true)
                }
            }
            self.q.asyncAfter(deadline: .now() + 30) { [weak self] in
                guard let self else { return }
                guard self.epoch == e, self.task === t, self.state.hasPending(id) else { return }
                _ = self.state.completePublish(id: id, ok: false)
                self.teardown(reconnect: true)
            }
        }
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
