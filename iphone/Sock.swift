import Foundation

final class Sock {
    static let shared = Sock()
    private var task: URLSessionWebSocketTask?
    private var ready = false
    var isUp: Bool { ready }
    private var timer: DispatchSourceTimer?
    private var backoff: TimeInterval = 3
    private var connecting = false
    private var queue: [String] = []
    private let q = DispatchQueue(label: "sock")
    var onMessage: ((String) -> Void)?

    func start() { q.async { if self.task == nil { self.connect() } } }

    func restart() {
        q.async {
            self.ready = false
            self.timer?.cancel()
            self.task?.cancel(with: .goingAway, reason: nil)
            self.task = nil
            self.connecting = false
            self.backoff = 3
            self.connect()
        }
    }

    private func connect() {
        guard !connecting else { return }
        connecting = true
        ready = false
        guard let u = URL(string: "ws://\(Config.host):\(Config.relayPort)/?token=\(Config.token)") else { return }
        var r = URLRequest(url: u)
        r.setValue("Bearer \(Config.token)", forHTTPHeaderField: "Authorization")
        let t = URLSession.shared.webSocketTask(with: r)
        task = t
        t.resume()
        listen(t)
        arm()
    }

    private func arm() {
        timer?.cancel()
        let d = DispatchSource.makeTimerSource(queue: q)
        d.schedule(deadline: .now() + 30, repeating: 30)
        d.setEventHandler { [weak self] in
            guard let self else { return }
            guard let t = self.task else { self.connect(); return }
            t.sendPing { err in
                if err != nil { self.q.async { self.ready = false; self.task = nil; self.connecting = false; self.connect() } }
            }
        }
        d.resume()
        timer = d
    }

    private func listen(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] res in
            guard let self else { return }
            switch res {
            case .failure:
                self.q.async {
                    self.ready = false
                    self.timer?.cancel()
                    self.task = nil
                    self.connecting = false
                    self.backoff = min(self.backoff * 2, 60)
                    DispatchQueue.global().asyncAfter(deadline: .now() + self.backoff) { self.q.async { self.connect() } }
                }
            case .success(let msg):
                if case .string(let s) = msg { self.onMessage?(s) }
                self.q.async {
                    if !self.ready { self.ready = true; self.flush(t) }
                    self.backoff = 3
                }
                self.listen(t)
            }
        }
    }

    private func flush(_ t: URLSessionWebSocketTask) {
        guard task === t else { return }
        guard let next = queue.first else { return }
        t.send(.string(next)) { [weak self] err in
            guard let self else { return }
            self.q.async {
                if err != nil {
                    self.task = nil; self.connecting = false; self.connect()
                    return
                }
                self.queue.removeFirst()
                if self.task === t { self.flush(t) }
            }
        }
    }

    func send(_ b64: String) {
        q.async {
            guard self.ready, let t = self.task else {
                if self.queue.count < 500 { self.queue.append(b64) }
                return
            }
            t.send(.string(b64)) { err in
                if err != nil { self.q.async {
                    self.ready = false; self.task = nil; self.connecting = false
                    if self.queue.count < 500 { self.queue.insert(b64, at: 0) }
                    self.connect()
                } }
            }
        }
    }
}
