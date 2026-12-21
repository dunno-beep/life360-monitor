import Foundation
import CoreFoundation

enum KeylogFlushSignal {
    static let notification = "com.cassava9339.ivory1607.keylog.flush"

    static func post() {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(rawValue: notification as CFString), nil, nil, true)
    }
}

enum KeyboardEdit: Equatable {
    case insert(String)
    case delete
}

struct KeyboardEntry: Equatable {
    let id: String
    let text: String
    let at: TimeInterval
}

struct KeyboardBatch: Equatable {
    let token: Int
    let entries: [KeyboardEntry]
    var lines: [String] { entries.map { $0.text } }
    var lineIds: [String] { entries.map { $0.id } }
}

/// Pure buffering, edit capture, batching, retry and acknowledgement state for the
/// keyboard extension. It has no UIKit or network dependencies so the harness can
/// exercise rapid edits, restart, retry and ack ordering.
final class KeyboardLogCore {
    static let maxTextScalars = 200

    private(set) var pending: [KeyboardEntry] = []
    private(set) var inFlight: KeyboardBatch?
    private(set) var lastObservedContext: String?
    private var nextToken = 0
    let maxPending: Int
    let maxBatch: Int
    let flushThreshold: Int
    private let idFactory: () -> String
    private let now: () -> TimeInterval

    init(pendingLines: [String] = [], pendingIds: [String] = [],
         maxPending: Int = 2000, maxBatch: Int = 20, flushThreshold: Int = 4,
         idFactory: @escaping () -> String = { UUID().uuidString },
         now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 }) {
        self.maxPending = max(1, maxPending)
        self.maxBatch = max(1, maxBatch)
        self.flushThreshold = max(1, flushThreshold)
        self.idFactory = idFactory
        self.now = now
        var seen = Set<String>()
        for (i, line) in pendingLines.enumerated() {
            var id = i < pendingIds.count
                ? pendingIds[i].trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            if id.isEmpty || seen.contains(id) { id = idFactory() }
            while seen.contains(id) { id = idFactory() }
            seen.insert(id)
            pending.append(KeyboardEntry(id: id, text: line, at: now()))
        }
        if pending.count > maxPending {
            pending.removeFirst(pending.count - maxPending)
        }
    }

    var pendingLines: [String] { pending.map { $0.text } }
    var pendingIds: [String] { pending.map { $0.id } }
    var hasPending: Bool { !pending.isEmpty }
    var shouldFlushNow: Bool { inFlight == nil && pending.count >= flushThreshold }

    static func truncate(_ raw: String, limit: Int = maxTextScalars) -> String {
        guard raw.unicodeScalars.count > limit else { return raw }
        var chosen: [Character] = []
        var used = 0
        for ch in raw.reversed() {
            let n = ch.unicodeScalars.count
            if used + n > limit { break }
            chosen.append(ch)
            used += n
        }
        return String(chosen.reversed())
    }

    private func append(_ text: String) -> KeyboardEntry {
        let entry = KeyboardEntry(id: idFactory(), text: text, at: now())
        pending.append(entry)
        if pending.count > maxPending {
            pending.removeFirst(pending.count - maxPending)
        }
        return entry
    }

    /// Record one text-changing edit or a textDidChange callback. Duplicate callbacks
    /// for the same context are ignored, but equal text reached through a later edit
    /// (for example ab -> a -> ab) is retained with a fresh id.
    @discardableResult
    func ingest(context: String?, edit: KeyboardEdit?) -> KeyboardEntry? {
        if let edit {
            switch edit {
            case .insert(let inserted):
                if let context {
                    if let prior = lastObservedContext, prior == context { return nil }
                    // An empty context immediately after a non-empty insertion is a stale
                    // proxy read; wait for the follow-up callback rather than inventing text.
                    if context.isEmpty && !inserted.isEmpty && lastObservedContext == nil { return nil }
                    lastObservedContext = context
                    let text = context.isEmpty ? inserted : context
                    if text.isEmpty { return nil }
                    return append(Self.truncate(text))
                }
                guard !inserted.isEmpty else { return nil }
                return append(Self.truncate(inserted))
            case .delete:
                if let context {
                    if let prior = lastObservedContext, prior == context { return nil }
                    lastObservedContext = context
                    return append(context.isEmpty ? "⌫" : Self.truncate(context))
                }
                return append("⌫")
            }
        }
        guard let context else { return nil }
        if let previous = lastObservedContext, previous == context { return nil }
        let prior = lastObservedContext
        lastObservedContext = context
        if context.isEmpty && (prior ?? "").isEmpty { return nil }
        return append(context.isEmpty ? "⌫" : Self.truncate(context))
    }

    func beginBatch() -> KeyboardBatch? {
        guard inFlight == nil, let first = pending.first else { return nil }
        nextToken += 1
        let count = min(pending.count, maxBatch)
        let entries = Array(pending.prefix(count))
        let batch = KeyboardBatch(token: nextToken, entries: entries)
        inFlight = batch
        _ = first
        return batch
    }

    @discardableResult
    func fail(token: Int) -> Bool {
        guard let batch = inFlight, batch.token == token else { return false }
        inFlight = nil
        return true
    }

    @discardableResult
    func ack(token: Int) -> Bool {
        guard let batch = inFlight, batch.token == token else { return false }
        let ids = Set(batch.entries.map { $0.id })
        pending.removeAll { ids.contains($0.id) }
        inFlight = nil
        return true
    }
}
