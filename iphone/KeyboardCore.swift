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

struct KeyboardEntry: Equatable, Codable {
    let id: String
    let text: String
    let at: TimeInterval
    let session: String
}

struct KeyboardBatch: Equatable {
    let token: Int
    let entries: [KeyboardEntry]
    var lines: [String] { entries.map { $0.text } }
    var lineIds: [String] { entries.map { $0.id } }
}

/// Pure durable capture, batching, retry and acknowledgement state for the
/// keyboard extension. Entries are per-edit deltas (never whole-context snapshot
/// copies), have stable ids, persist as a single JSON blob, and are never silently
/// evicted when the queue grows.
final class KeyboardLogCore {
    static let maxTextScalars = 200

    private(set) var pending: [KeyboardEntry] = []
    private(set) var inFlight: KeyboardBatch?
    private(set) var lastObservedContext: String?
    private(set) var session: String = "s0"
    private(set) var storageGap = false
    private(set) var gapNotice = ""
    private var sessionSeq = 0
    private var lastStamp: TimeInterval = 0
    private var nextToken = 0
    private var attemptedIds = Set<String>()
    let maxPending: Int
    let maxBatch: Int
    let flushThreshold: Int
    private let idFactory: () -> String
    private let now: () -> TimeInterval

    init(pendingLines: [String] = [], pendingIds: [String] = [],
         maxPending: Int = 100_000, maxBatch: Int = 20, flushThreshold: Int = 4,
         idFactory: @escaping () -> String = { UUID().uuidString },
         now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 },
         persistedJSON: String? = nil) {
        self.maxPending = max(1, maxPending)
        self.maxBatch = max(1, maxBatch)
        self.flushThreshold = max(1, flushThreshold)
        self.idFactory = idFactory
        self.now = now
        var restored: [KeyboardEntry] = []
        if let persistedJSON, let decoded = Self.decodePending(persistedJSON) {
            restored = decoded
        } else {
            for (i, line) in pendingLines.enumerated() {
                let id = i < pendingIds.count ? pendingIds[i].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                restored.append(KeyboardEntry(id: id, text: line, at: now(), session: "legacy"))
            }
        }
        var seen = Set<String>()
        for entry in restored { if entry.at > lastStamp { lastStamp = entry.at } }
        for var entry in restored {
            var id = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            if id.isEmpty || seen.contains(id) { id = idFactory() }
            while seen.contains(id) { id = idFactory() }
            seen.insert(id)
            if id != entry.id {
                entry = KeyboardEntry(id: id, text: entry.text, at: entry.at, session: entry.session)
            }
            pending.append(entry)
            attemptedIds.insert(id)
        }
        if pending.count > maxPending {
            storageGap = true
            gapNotice = "keylog storage ceiling — \(pending.count) entries pending; none discarded"
        }
    }

    var pendingLines: [String] { pending.map { $0.text } }
    var pendingIds: [String] { pending.map { $0.id } }
    var hasPending: Bool { !pending.isEmpty }
    var shouldFlushNow: Bool { inFlight == nil && pending.count >= flushThreshold }

    static func truncate(_ raw: String, limit: Int = maxTextScalars) -> String {
        let parts = Self.chunks(raw, limit: limit)
        guard parts.count > 1 else { return raw }
        return parts.last ?? raw
    }

    static func chunks(_ raw: String, limit: Int = maxTextScalars) -> [String] {
        guard raw.unicodeScalars.count > limit else { return raw.isEmpty ? [] : [raw] }
        var out: [String] = []
        var current = ""
        var used = 0
        for ch in raw {
            let n = ch.unicodeScalars.count
            if used + n > limit && !current.isEmpty {
                out.append(current)
                current = ""
                used = 0
            }
            current.append(ch)
            used += n
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    func encodedState() -> String? {
        guard let data = try? JSONEncoder().encode(pending) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decodePending(_ raw: String?) -> [KeyboardEntry]? {
        guard let raw, !raw.isEmpty, let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode([KeyboardEntry].self, from: data)
    }

    func beginSession() {
        sessionSeq += 1
        session = "s\(sessionSeq)"
    }

    private func append(_ text: String) -> KeyboardEntry {
        let raw = now()
        let stamp = max(raw, lastStamp + 0.000001)
        lastStamp = stamp
        let entry = KeyboardEntry(id: idFactory(), text: text, at: stamp, session: session)
        pending.append(entry)
        if pending.count > maxPending {
            coalesceFreshEntries()
            if pending.count > maxPending {
                storageGap = true
                gapNotice = "keylog storage ceiling — \(pending.count) entries pending; none discarded"
            }
        }
        return entry
    }

    @discardableResult
    private func appendText(_ text: String) -> KeyboardEntry? {
        let parts = Self.chunks(text)
        var first: KeyboardEntry?
        for part in parts {
            let entry = append(part)
            if first == nil { first = entry }
        }
        return first
    }

    /// Safe storage coalescing only touches fresh, never-attempted adjacent entries
    /// from the same session and concatenates their exact characters. Entries that
    /// may already have reached the relay keep their stable ids untouched.
    private func coalesceFreshEntries() {
        guard pending.count > 1 else { return }
        var out: [KeyboardEntry] = []
        out.reserveCapacity(pending.count)
        for entry in pending {
            if let last = out.last,
               last.session == entry.session,
               !attemptedIds.contains(last.id),
               !attemptedIds.contains(entry.id),
               last.text.unicodeScalars.count + entry.text.unicodeScalars.count <= Self.maxTextScalars {
                out[out.count - 1] = KeyboardEntry(id: last.id, text: last.text + entry.text,
                                                   at: last.at, session: last.session)
            } else {
                out.append(entry)
            }
        }
        pending = out
    }

    /// Record one text-changing edit or a textDidChange callback. Explicit edits
    /// store the actual inserted delta or a backspace marker (never a whole-context
    /// copy). Duplicate callbacks for the same already-observed context are ignored,
    /// while identical text typed at a later time gets a fresh stable id.
    @discardableResult
    func ingest(context: String?, edit: KeyboardEdit?) -> KeyboardEntry? {
        if let edit {
            switch edit {
            case .insert(let inserted):
                guard !inserted.isEmpty else { return nil }
                if let context {
                    if let prior = lastObservedContext, prior == context { return nil }
                    lastObservedContext = context.isEmpty ? inserted : context
                    return appendText(inserted)
                }
                return appendText(inserted)
            case .delete:
                if let context {
                    if let prior = lastObservedContext, prior == context { return nil }
                    let hadPrior = lastObservedContext != nil
                    lastObservedContext = context
                    if !hadPrior && context.isEmpty { return nil }
                    return append("⌫")
                }
                return append("⌫")
            }
        }
        guard let context else { return nil }
        return ingestCallback(context)
    }

    private func ingestCallback(_ context: String) -> KeyboardEntry? {
        if let prior = lastObservedContext, prior == context { return nil }
        let previous = lastObservedContext
        lastObservedContext = context
        guard let previous else {
            guard !context.isEmpty else { return nil }
            return appendText(context)
        }
        if previous == context { return nil }
        let prevChars = Array(previous)
        let curChars = Array(context)
        var prefix = 0
        while prefix < prevChars.count && prefix < curChars.count && prevChars[prefix] == curChars[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < prevChars.count - prefix && suffix < curChars.count - prefix &&
              prevChars[prevChars.count - 1 - suffix] == curChars[curChars.count - 1 - suffix] {
            suffix += 1
        }
        let removed = prevChars.count - prefix - suffix
        let added = curChars.count - prefix - suffix
        var first: KeyboardEntry?
        if removed > 0 { first = append("⌫") }
        if added > 0 {
            let inserted = String(curChars[prefix..<(prefix + added)])
            if let e = appendText(inserted), first == nil { first = e }
        }
        return first
    }

    func beginBatch() -> KeyboardBatch? {
        guard inFlight == nil, !pending.isEmpty else { return nil }
        nextToken += 1
        let count = min(pending.count, maxBatch)
        let entries = Array(pending.prefix(count))
        let batch = KeyboardBatch(token: nextToken, entries: entries)
        inFlight = batch
        for entry in entries { attemptedIds.insert(entry.id) }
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
        for id in ids { attemptedIds.remove(id) }
        inFlight = nil
        return true
    }
}
