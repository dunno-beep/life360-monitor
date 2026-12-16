import Foundation

final class Sock: NSObject, URLSessionWebSocketDelegate {
    static let shared = Sock()
    private struct Item {
        let text: String
        let completion: ((Bool) -> Void)?
    }
    private var task: URLSessionWebSocketTask?
    private let rlock = NSLock()
    private var _ready = false
    private var ready: Bool {
        get { rlock.lock(); defer { rlock.unlock() }; return _ready }
        set { rlock.lock(); _ready = newValue; rlock.unlock() }
    }
    var isUp: Bool { ready }
    private var timer: DispatchSourceTimer?
    private var backoff: TimeInterval = 3
    private var connecting = false
    private var queue: [Item] = []
    private var sending = false
    private let q = DispatchQueue(label: "sock")
    private lazy var session: URLSession = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    var onMessage: ((String) -> Void)?
    var onUp: (() -> Void)?

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocolName: String?) {
        q.async {
            guard self.task === webSocketTask else { return }
            if !self.ready {
                self.ready = true
                self.backoff = 3
                self.flush(webSocketTask)
                self.onUp?()
            }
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

    private func connect() {
        guard !connecting else { return }
        connecting = true
        self.ready = false
        guard let u = URL(string: "ws://\(Config.host):\(Config.relayPort)/?token=\(Config.token)") else { connecting = false; return }
        var r = URLRequest(url: u)
        r.setValue("Bearer \(Config.token)", forHTTPHeaderField: "Authorization")
        let t = session.webSocketTask(with: r)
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
            t.sendPing { [weak self] err in
                guard let self else { return }
                if err != nil { self.q.async { guard self.task === t else { return }; self.teardown(reconnect: true) } }
            }
        }
        d.resume()
        timer = d
    }

    private func teardown(reconnect: Bool, immediate: Bool = false) {
        self.ready = false
        timer?.cancel(); timer = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        connecting = false
        sending = false
        let dropped = queue
        queue.removeAll()
        for item in dropped { item.completion?(false) }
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
                    if !self.ready {
                        self.ready = true
                        self.backoff = 3
                        self.flush(t)
                        self.onUp?()
                    }
                    self.listen(t)
                }
            }
        }
    }

    private func flush(_ t: URLSessionWebSocketTask) {
        guard task === t, ready, !sending, let item = queue.first else { return }
        sending = true
        t.send(.string(item.text)) { [weak self] err in
            guard let self else { return }
            self.q.async {
                guard self.task === t else { return }
                self.sending = false
                if err != nil {
                    self.teardown(reconnect: true)
                    return
                }
                if !self.queue.isEmpty { self.queue.removeFirst() }
                item.completion?(true)
                self.flush(t)
            }
        }
    }

    func send(_ b64: String) {
        q.async {
            guard self.queue.count < 500 else { return }
            self.queue.append(Item(text: b64, completion: nil))
            if self.ready, let t = self.task { self.flush(t) }
        }
    }

    func sendTracked(_ b64: String, completion: @escaping (Bool) -> Void) {
        q.async {
            guard self.ready, let t = self.task, self.queue.count < 500 else {
                completion(false); return
            }
            self.queue.append(Item(text: b64, completion: completion))
            self.flush(t)
        }
    }
}
