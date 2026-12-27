import Foundation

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
    var ats: [TimeInterval] { entries.map { $0.at } }
    var sessions: [String] { entries.map { $0.session } }
}

/// Pure durable capture, batching, retry and acknowledgement state for the
/// keyboard extension. Entries are per-edit deltas with stable ids and capture
/// timestamps; the queue is byte-budgeted and never silently evicts records.
final class KeyboardLogCore {
    static let maxTextScalars = 200

    /// Capture-first. While true, an insert is always appended; a stale document context produces
    /// a duplicate rather than a dropped keystroke. Flip to false once duplicate suppression has
    /// been validated on a device.
    static let preferCapture = true
    static var preferCaptureOverride: Bool? = nil

    private(set) var pending: [KeyboardEntry] = []
    private(set) var inFlight: KeyboardBatch?
    private var contextHistory: [String] = []
    private var lastObservedContext: String? { contextHistory.first }
    private func hasContext(_ c: String) -> Bool { contextHistory.contains(c) }
    private func pushContext(_ c: String) {
        contextHistory.insert(c, at: 0)
        if contextHistory.count > 4 { contextHistory.removeLast(contextHistory.count - 4) }
    }
    private(set) var session: String = "s0"
    private(set) var storageGap = false
    private(set) var gapNotice = ""
    private(set) var totalBytes = 0
    private var sessionSeq = 0
    private var nextToken = 0
    private var attemptedIds = Set<String>()
    let maxBytes: Int
    let maxBatch: Int
    let flushThreshold: Int
    private let idFactory: () -> String
    private let now: () -> TimeInterval
    private var lastAt: TimeInterval = 0
    private var lastInsertText = ""
    private var lastInsertAt: TimeInterval = 0
    private var lastDeleteAt: TimeInterval = 0
    private var lastEditWasDelete = false

    init(pendingLines: [String] = [], pendingIds: [String] = [],
         maxBytes: Int = 2_000_000, maxBatch: Int = 20, flushThreshold: Int = 4,
         idFactory: @escaping () -> String = { UUID().uuidString },
         now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 },
         persistedJSON: String? = nil) {
        self.maxBytes = max(4096, maxBytes)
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
            totalBytes += Self.cost(entry)
        }
        checkBudget()
    }

    var pendingLines: [String] { pending.map { $0.text } }
    var pendingIds: [String] { pending.map { $0.id } }
    var hasPending: Bool { !pending.isEmpty }
    var shouldFlushNow: Bool { inFlight == nil && pending.count >= flushThreshold }

    private static func cost(_ e: KeyboardEntry) -> Int { e.text.utf8.count + e.id.utf8.count + e.session.utf8.count + 64 }

    static func truncate(_ raw: String, limit: Int = maxTextScalars) -> String {
        let parts = chunks(raw, limit: limit)
        return parts.count > 1 ? (parts.last ?? raw) : raw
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
        lastInsertText = ""
        lastInsertAt = 0
        lastDeleteAt = 0
        lastEditWasDelete = false
    }

    private func nextTime() -> TimeInterval {
        let n = now()
        lastAt = n > lastAt ? n : lastAt + 0.001
        return lastAt
    }

    private func append(_ text: String) -> KeyboardEntry {
        let entry = KeyboardEntry(id: idFactory(), text: text, at: nextTime(), session: session)
        pending.append(entry)
        totalBytes += Self.cost(entry)
        checkBudget()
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

    /// Safe coalescing only touches fresh, never-attempted adjacent entries from
    /// the same session and concatenates exact characters. Attempted entries keep
    /// their stable ids for relay dedupe.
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
                out[out.count - 1] = KeyboardEntry(id: last.id, text: last.text + entry.text, at: last.at, session: last.session)
            } else {
                out.append(entry)
            }
        }
        pending = out
        totalBytes = pending.reduce(0) { $0 + Self.cost($1) }
    }

    private func checkBudget() {
        if totalBytes > maxBytes {
            coalesceFreshEntries()
            if totalBytes > maxBytes {
                storageGap = true
                gapNotice = "keylog storage ceiling reached - \(pending.count) entries retained, none discarded"
            }
        }
    }

    /// Bounds the extension's local ring: evicts the oldest undo/drop-safe entries
    /// once over capacity while keeping the in-flight batch intact for its ack.
    @discardableResult
    func trimToRingCap(_ cap: Int) -> Int {
        let limit = max(1, cap)
        guard pending.count > limit else { return 0 }
        let protected = Set(inFlight?.entries.map { $0.id } ?? [])
        var overflow = pending.count - limit
        var kept: [KeyboardEntry] = []
        kept.reserveCapacity(limit)
        var dropped = 0
        for entry in pending {
            if overflow > 0 && !protected.contains(entry.id) {
                overflow -= 1
                dropped += 1
            } else {
                kept.append(entry)
            }
        }
        if kept.count > limit {
            let extra = kept.count - limit
            kept.removeFirst(extra)
            dropped += extra
        }
        pending = kept
        totalBytes = pending.reduce(0) { $0 + Self.cost($1) }
        return dropped
    }

    @discardableResult
    func ingest(context: String?, edit: KeyboardEdit?) -> KeyboardEntry? {
        if let edit {
            switch edit {
            case .insert(let inserted):
                lastEditWasDelete = false
                guard !inserted.isEmpty else { return nil }
                let suppress = Self.preferCaptureOverride.map { !$0 } ?? !Self.preferCapture
                if suppress,
                   let context,
                   lastObservedContext == context,
                   lastInsertText == inserted,
                   now() - lastInsertAt < 0.05 {
                    return nil
                }
                if let context { pushContext(context.isEmpty ? inserted : context) }
                lastInsertText = inserted
                lastInsertAt = now()
                return appendText(inserted)
            case .delete:
                let t = now()
                let sameContext = context == nil || lastObservedContext == context
                if lastEditWasDelete && sameContext && t - lastDeleteAt < 0.05 {
                    return nil
                }
                if let context { pushContext(context) }
                lastDeleteAt = t
                lastEditWasDelete = true
                return append("⌫")
            }
        }
        guard let context else { return nil }
        if hasContext(context) { return nil }
        let previous = lastObservedContext
        pushContext(context)
        guard let previous else { return context.isEmpty ? nil : appendText(context) }
        let prevChars = Array(previous), curChars = Array(context)
        var prefix = 0
        while prefix < prevChars.count && prefix < curChars.count && prevChars[prefix] == curChars[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < prevChars.count - prefix && suffix < curChars.count - prefix &&
              prevChars[prevChars.count - 1 - suffix] == curChars[curChars.count - 1 - suffix] { suffix += 1 }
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
        let entries = Array(pending.prefix(min(pending.count, maxBatch)))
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
        totalBytes = pending.reduce(0) { $0 + Self.cost($1) }
        for id in ids { attemptedIds.remove(id) }
        inFlight = nil
        return true
    }
}
