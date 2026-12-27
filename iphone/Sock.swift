import Foundation

final class Sock: NSObject, URLSessionWebSocketDelegate {
    static let shared = Sock()
    private var task: URLSessionWebSocketTask?
    private let rlock = NSLock()
    private var _ready = false
    private let state = SocketCore()
    private var epoch = 0
    private var ready: Bool {
        get { rlock.lock(); defer { rlock.unlock() }; return _ready }
        set { rlock.lock(); _ready = newValue; rlock.unlock() }
    }
    var isUp: Bool { ready }
    private var timer: DispatchSourceTimer?
    private var backoff: TimeInterval = 3
    private var connecting = false
    private let q = DispatchQueue(label: "sock")
    private lazy var session: URLSession = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    var onMessage: ((String) -> Void)?
    var onUp: (() -> Void)?

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocolName: String?) {
        q.async {
            guard self.task === webSocketTask else { return }
            self.opened(webSocketTask)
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

    func restart() {
        q.async { self.teardown(reconnect: true, immediate: true) }
    }

    private func setStateReady(_ value: Bool) {
        ready = value
    }

    private func connect() {
        guard !connecting else { return }
        connecting = true
        ready = false
        epoch = state.beginConnect()
        let target = Tailnet.up ? Config.host : (Config.lanHostFresh ?? Config.host)
        guard let u = URL(string: "ws://\(target):\(Config.relayPort)/?token=\(Config.token)") else {
            connecting = false; return
        }
        Diag.log("sock connect \(target):\(Config.relayPort)")
        var r = URLRequest(url: u)
        r.setValue("Bearer \(Config.token)", forHTTPHeaderField: "Authorization")
        let t = session.webSocketTask(with: r)
        task = t
        t.resume()
        listen(t)
        arm()
    }

    private func opened(_ t: URLSessionWebSocketTask) {
        guard task === t, state.markOpen(epoch: epoch) else { return }
        setStateReady(true)
        backoff = 3
        Diag.log("sock open")
        flush(t)
        onUp?()
    }

    private func arm() {
        timer?.cancel()
        let d = DispatchSource.makeTimerSource(queue: q)
        d.schedule(deadline: .now() + 30, repeating: 30)
        d.setEventHandler { [weak self] in
            guard let self else { return }
            guard let t = self.task else { self.connect(); return }
            let e = self.epoch
            t.sendPing { [weak self] err in
                guard let self, err != nil else { return }
                self.q.async {
                    guard self.task === t, self.epoch == e else { return }
                    self.teardown(reconnect: true)
                }
            }
        }
        d.resume()
        timer = d
    }

    private func teardown(reconnect: Bool, immediate: Bool = false) {
        let dropped = state.disconnect(epoch: epoch)
        ready = false
        timer?.cancel(); timer = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        connecting = false
        if let dropped {
            for cb in dropped { cb(false) }
        }
        if dropped != nil || ready { Diag.log("sock down") }
        Outbox.shared.transportDead("sock")
        guard reconnect else { return }
        let wait = immediate ? 0 : backoff
        backoff = min(max(backoff * 2, 3), 60)
        if wait <= 0 { connect() }
        else { q.asyncAfter(deadline: .now() + wait) { [weak self] in self?.connect() } }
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
                    if case .string(let s) = msg { self.onMessage?(s) }
                    self.opened(t)
                    guard self.task === t else { return }
                    self.listen(t)
                }
            }
        }
    }

    private func flush(_ t: URLSessionWebSocketTask) {
        guard task === t, let item = state.beginSend(epoch: epoch) else { return }
        t.send(.string(item.text)) { [weak self] err in
            guard let self else { return }
            self.q.async {
                guard self.task === t else { return }
                switch self.state.finishSend(epoch: self.epoch, token: item.token, ok: err == nil) {
                case .advanced:
                    self.flush(t)
                case .failed:
                    self.teardown(reconnect: true)
                case .stale:
                    break
                }
            }
        }
    }

    func send(_ b64: String) {
        q.async {
            guard self.state.enqueue(epoch: nil, text: b64, requireReady: false, completion: nil) else { return }
            if self.state.isReady, let t = self.task { self.flush(t) }
        }
    }

    func sendTracked(_ b64: String, completion: @escaping (Bool) -> Void) {
        q.async {
            guard self.state.isReady, let t = self.task else {
                completion(false); return
            }
            guard self.state.enqueue(epoch: self.epoch, text: b64, requireReady: true, completion: completion) else {
                completion(false); return
            }
            self.flush(t)
        }
    }
}
