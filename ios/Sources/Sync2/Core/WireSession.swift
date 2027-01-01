import Foundation

final class WireSession {
    let transport: TransportFacade
    let crypto: WireCrypto
    let store: CryptoStateStore
    let outbox: OutboxCore
    var onCommand: (([String: Any]) -> Void)?
    var onMediaAck: (([String: Any]) -> Void)?
    var onTransport: ((TransportKind, Bool) -> Void)?

    private let q = DispatchQueue(label: "sync2.wire")
    private var ackWork: DispatchWorkItem?
    private var retryWork: DispatchWorkItem?
    private var lastTransport: TransportKind = .none
    private var attemptToken = 0

    init(transport: TransportFacade,
         crypto: WireCrypto = WireCrypto(),
         store: CryptoStateStore = UserDefaultsCryptoStore(),
         outbox: OutboxCore? = nil) {
        self.transport = transport
        self.crypto = crypto
        self.store = store
        if let outbox {
            self.outbox = outbox
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            let url = docs?.appendingPathComponent("outbox.jsonl")
            self.outbox = OutboxCore(fileURL: url)
        }
        transport.onReceive = { [weak self] data in self?.receive(data) }
        transport.onStateChange = { [weak self] up in
            guard let self else { return }
            self.q.async { self.transportChanged(up: up) }
        }
    }

    func start() {
        transport.connect()
    }

    func stop() {
        transport.disconnect()
    }

    func enqueue(_ object: [String: Any]) {
        q.async {
            _ = self.outbox.enqueue(object)
            self.flushLocked()
        }
    }

    func flush() {
        q.async { self.flushLocked() }
    }

    func sendEphemeral(_ object: [String: Any]) {
        q.async {
            guard self.transport.isUp else { return }
            do {
                let frame = try self.crypto.sealMessage(object, direction: 0, store: self.store)
                self.transport.send(frame)
            } catch {
                Diag.shared.log("wire ephemeral failed: \(error)")
            }
        }
    }

    var isTransportUp: Bool { transport.isUp }

    // Plaintext control envelope for chunked media. The blob ciphertext inside
    // each chunk is already sealed; the counter advances once per whole blob.
    func sendPlainJSON(_ object: [String: Any]) -> Bool {
        guard transport.isUp, JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return false
        }
        transport.send(data)
        return true
    }

    private func parse(_ line: String) -> [String: Any]? {
        guard let d = line.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }

    private func transportChanged(up: Bool) {
        let kind = up ? transport.active : .none
        if up {
            // A reconnected transport starts a fresh relay session. The relay
            // resets its receive counters on device connect, so reset the
            // persisted receive high-water mark for server direction 1 too.
            store.resetHighWater(direction: 1)
            if lastTransport != kind {
                _ = outbox.cancelForTransportChange(kind.rawValue)
            }
            lastTransport = kind
            cancelTimers()
            onTransport?(kind, true)
            flushLocked()
        } else {
            cancelTimers()
            _ = outbox.cancelForTransportChange("")
            lastTransport = .none
            onTransport?(.none, false)
        }
    }

    private func flushLocked() {
        guard ackWork == nil, retryWork == nil, let attempt = outbox.beginAttempt(transport: transport.active.rawValue) else { return }
        guard let obj = parse(attempt.line) else {
            _ = outbox.ack(id: attempt.id)
            flushLocked()
            return
        }
        attemptToken = attempt.token
        do {
            let frame = try crypto.sealMessage(obj, direction: 0, store: store)
            transport.send(frame)
            _ = outbox.markSent(token: attempt.token)
            scheduleAckTimeout(token: attempt.token)
        } catch {
            _ = outbox.complete(token: attempt.token, ok: false)
            Diag.shared.log("wire seal failed: \(error)")
            scheduleRetry()
        }
    }

    private func scheduleAckTimeout(token: Int) {
        ackWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.q.async {
                self.ackWork = nil
                if self.outbox.timeout(token: token) {
                    Diag.shared.log("outbox ack timeout")
                    self.scheduleRetryLocked()
                }
            }
        }
        ackWork = w
        q.asyncAfter(deadline: .now() + 10, execute: w)
    }

    private func scheduleRetry() {
        q.async { self.scheduleRetryLocked() }
    }

    private func scheduleRetryLocked() {
        retryWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.q.async {
                self.retryWork = nil
                self.flushLocked()
            }
        }
        retryWork = w
        q.asyncAfter(deadline: .now() + 3, execute: w)
    }

    private func cancelTimers() {
        ackWork?.cancel(); ackWork = nil
        retryWork?.cancel(); retryWork = nil
    }

    private func receive(_ data: Data) {
        q.async {
            do {
                let opened = try self.crypto.openMessageDetailed(data, direction: 1, store: self.store)
                if opened.duplicate { return }
                let obj = opened.object
                if (obj["type"] as? String) == "ack", let id = obj["id"] as? String {
                    let accepted = self.outbox.ack(id: id)
                    self.crypto.commitId(id, store: self.store)
                    if accepted {
                        self.cancelTimers()
                        self.flushLocked()
                    }
                    return
                }
                let cmd = obj
                DispatchQueue.main.async { self.onCommand?(cmd) }
                self.crypto.commitId(cmd["id"] as? String ?? "", store: self.store)
            } catch {
                if let any = try? JSONSerialization.jsonObject(with: data),
                   let plain = any as? [String: Any],
                   (plain["type"] as? String) == "mediaAck" {
                    self.onMediaAck?(plain)
                    return
                }
                Diag.shared.log("wire reject: \(error)")
            }
        }
    }
}
