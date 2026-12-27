import Foundation

struct OutboxEntry: Equatable {
    let id: String
    let line: String
}

struct OutboxAttempt: Equatable {
    let token: Int
    let id: String
    let line: String
    let transport: String
}

final class OutboxCore {
    let fileURL: URL?
    let maxBytes: Int
    private(set) var pending: [OutboxEntry] = []
    private(set) var totalBytes = 0
    private(set) var inFlightId: String?
    private(set) var inFlightTransport: String?
    private(set) var inFlightToken = 0
    private var waitingAck = false
    private var nextToken = 0
    private var dropped = 0

    init(fileURL: URL? = nil, maxBytes: Int = 2_000_000) {
        self.fileURL = fileURL
        self.maxBytes = max(1, maxBytes)
        load()
    }

    var pendingIds: [String] { pending.map { $0.id } }
    var pendingLines: [String] { pending.map { $0.line } }
    var droppedCount: Int { dropped }
    var isWaitingAck: Bool { waitingAck }

    private func load() {
        guard let fileURL, let text = try? String(contentsOf: fileURL, encoding: .utf8), !text.isEmpty else { return }
        var out: [OutboxEntry] = []
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(raw)
            guard let d = line.data(using: .utf8),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let id = o["id"] as? String, !id.isEmpty else { continue }
            if out.contains(where: { $0.id == id }) { continue }
            out.append(OutboxEntry(id: id, line: line))
        }
        pending = out
        totalBytes = pending.reduce(0) { $0 + $1.line.utf8.count + 1 }
        enforceCap()
        persist()
    }

    private func persist() {
        guard let fileURL else { return }
        let text = pending.isEmpty ? "" : pending.map { $0.line }.joined(separator: "\n") + "\n"
        try? text.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    @discardableResult
    func enqueue(_ object: [String: Any], id explicitId: String? = nil) -> String? {
        var rec = object
        let id: String
        if let explicitId, !explicitId.isEmpty { id = explicitId }
        else if let existing = rec["id"] as? String, !existing.isEmpty { id = existing }
        else { id = UUID().uuidString }
        rec["id"] = id
        if pending.contains(where: { $0.id == id }) { return nil }
        guard JSONSerialization.isValidJSONObject(rec),
              let d = try? JSONSerialization.data(withJSONObject: rec, options: [.sortedKeys]),
              let line = String(data: d, encoding: .utf8) else { return nil }
        pending.append(OutboxEntry(id: id, line: line))
        totalBytes += line.utf8.count + 1
        enforceCap()
        persist()
        return id
    }

    private func enforceCap() {
        while totalBytes > maxBytes && !pending.isEmpty {
            var idx = 0
            if let inFlightId, pending.first?.id == inFlightId, pending.count > 1 { idx = 1 }
            let removed = pending.remove(at: idx)
            totalBytes -= removed.line.utf8.count + 1
            dropped += 1
        }
        totalBytes = pending.reduce(0) { $0 + $1.line.utf8.count + 1 }
    }

    func beginAttempt(transport: String) -> OutboxAttempt? {
        guard !transport.isEmpty, inFlightId == nil, let first = pending.first else { return nil }
        nextToken += 1
        inFlightId = first.id
        inFlightTransport = transport
        inFlightToken = nextToken
        waitingAck = false
        return OutboxAttempt(token: nextToken, id: first.id, line: first.line, transport: transport)
    }

    @discardableResult
    func markSent(token: Int) -> Bool {
        guard token == inFlightToken, inFlightId != nil, !waitingAck else { return false }
        waitingAck = true
        return true
    }

    @discardableResult
    func ack(id: String) -> Bool {
        guard let idx = pending.firstIndex(where: { $0.id == id }) else { return false }
        let removed = pending.remove(at: idx)
        totalBytes -= removed.line.utf8.count + 1
        if inFlightId == id {
            inFlightId = nil
            inFlightTransport = nil
            waitingAck = false
            inFlightToken += 1
        }
        persist()
        return true
    }

    @discardableResult
    func complete(token: Int, ok: Bool) -> Bool {
        guard token == inFlightToken, inFlightId != nil else { return false }
        if ok {
            waitingAck = true
        } else {
            inFlightId = nil
            inFlightTransport = nil
            waitingAck = false
        }
        return true
    }

    @discardableResult
    func timeout(token: Int) -> Bool {
        guard token == inFlightToken, inFlightId != nil else { return false }
        inFlightId = nil
        inFlightTransport = nil
        waitingAck = false
        inFlightToken += 1
        return true
    }

    @discardableResult
    func cancelForTransportChange(_ transport: String) -> Bool {
        guard let current = inFlightTransport, current != transport else { return false }
        inFlightId = nil
        inFlightTransport = nil
        waitingAck = false
        inFlightToken += 1
        return true
    }

    func object(for attempt: OutboxAttempt) -> [String: Any]? {
        guard let d = attempt.line.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return o
    }
}
