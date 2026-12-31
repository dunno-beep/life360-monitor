import Foundation

final class WebSocketTransport: NSObject, ManagedTransport, URLSessionWebSocketDelegate {
    let url: URL
    let bearer: String?
    let policy: ReconnectPolicy
    var onReceive: ((Data) -> Void)?
    var onStateChange: ((Bool) -> Void)?

    private let q = DispatchQueue(label: "sync2.transport.ws")
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var pingTimer: DispatchSourceTimer?
    private var reconnectWork: DispatchWorkItem?
    private var attempts = 0
    private var stopped = true
    private var up = false

    var isUp: Bool {
        lock.lock(); defer { lock.unlock() }
        return up
    }

    init(url: URL, bearer: String? = nil, policy: ReconnectPolicy = ReconnectPolicy()) {
        self.url = url
        self.bearer = bearer
        self.policy = policy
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
            self.setUp(false)
        }
    }

    func send(_ data: Data) {
        q.async {
            guard self.up, let t = self.task else { return }
            t.send(.data(data)) { err in
                if let err {
                    Diag.shared.log("transport failed kind=webSocket reason=send error=\(err.localizedDescription)")
                }
            }
        }
    }

    private func setUp(_ value: Bool) {
        lock.lock()
        let changed = up != value
        up = value
        lock.unlock()
        if changed { onStateChange?(value) }
    }

    private func open() {
        guard !stopped, task == nil else { return }
        var req = URLRequest(url: url)
        if let bearer, !bearer.isEmpty {
            req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        }
        let s = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        session = s
        let t = s.webSocketTask(with: req)
        task = t
        t.resume()
        listen(t)
    }

    private func listen(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] result in
            guard let self else { return }
            self.q.async {
                guard self.task === t else { return }
                switch result {
                case .success(let msg):
                    let data: Data?
                    switch msg {
                    case .data(let d): data = d
                    case .string(let s): data = s.data(using: .utf8)
                    @unknown default: data = nil
                    }
                    if let data { self.onReceive?(data) }
                    self.listen(t)
                case .failure(let error):
                    self.failed(t, reason: "read error=\(error.localizedDescription)")
                }
            }
        }
    }

    private func schedulePing() {
        pingTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: q)
        timer.schedule(deadline: .now() + 30, repeating: 30)
        timer.setEventHandler { [weak self] in
            guard let self, self.up, let t = self.task else { return }
            t.sendPing { [weak self] err in
                guard let err else { return }
                self?.q.async { self?.failed(t, reason: "ping error=\(err.localizedDescription)") }
            }
        }
        timer.resume()
        pingTimer = timer
    }

    private func logFailure(_ t: URLSessionWebSocketTask, reason: String) {
        var line = "transport failed kind=webSocket reason=\(reason)"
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
        setUp(false)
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
            self.attempts = 0
            self.setUp(true)
            self.schedulePing()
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
