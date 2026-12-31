import Foundation
import CryptoKit

final class KeylogForwarder {
    static let shared = KeylogForwarder()
    private let offsetKey = "sync2.keylog.offset"
    private let batchLimit = 100

    private var container: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier:
            AppConfig.appGroup)?.appendingPathComponent("keylog", isDirectory: true)
    }

    private init() {}

    private func logFiles() -> [URL] {
        guard let container,
              let urls = try? FileManager.default.contentsOfDirectory(
                at: container,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]) else { return [] }
        let jsonl = urls.filter { $0.pathExtension == "jsonl" }
        return jsonl.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if da != db { return da < db }
            return a.lastPathComponent < b.lastPathComponent
        }
    }

    private struct PendingLine {
        let text: String
        let at: TimeInterval
        let session: String
    }

    private func readBatch() -> [PendingLine] {
        guard container != nil else { return [] }
        var rawLines: [String] = []
        for file in logFiles() {
            guard let content = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for line in content.split(whereSeparator: \.isNewline) {
                let s = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { rawLines.append(s) }
            }
        }
        let defaults = UserDefaults.standard
        var offset = defaults.integer(forKey: offsetKey)
        if offset < 0 || offset > rawLines.count {
            offset = 0
            defaults.set(0, forKey: offsetKey)
        }
        guard offset < rawLines.count else {
            defaults.set(rawLines.count, forKey: offsetKey)
            return []
        }
        let end = min(rawLines.count, offset + batchLimit)
        var out: [PendingLine] = []
        for line in rawLines[offset..<end] {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = obj["text"] as? String else { continue }
            let at: TimeInterval
            if let n = obj["at"] as? NSNumber { at = n.doubleValue }
            else { at = Date().timeIntervalSince1970 }
            let session = obj["session"] as? String ?? ""
            out.append(PendingLine(text: text, at: at, session: session))
        }
        defaults.set(end, forKey: offsetKey)
        return out
    }

    // Reads JSONL files under container, oldest first. Returns at most
    // batchLimit unconsumed lines with their timestamps, then advances the
    // persisted offset. Offset resets to 0 if the file shrank (ring rotation).
    func pending() -> [(text: String, at: TimeInterval)] {
        readBatch().map { (text: $0.text, at: $0.at) }
    }

    private func lineId(_ text: String, _ at: TimeInterval) -> String {
        let digest = SHA256.hash(data: Data("\(text)|\(at)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // Convenience: drains pending() and enqueues to wire.
    func flush(wire: WireSession?) {
        guard let wire else { return }
        let entries = readBatch()
        guard !entries.isEmpty else { return }
        let lines = entries.map { $0.text }
        let lineIds = entries.map { lineId($0.text, $0.at) }
        let ats = entries.map { $0.at }
        let sessions = entries.map { $0.session }
        wire.enqueue([
            "type": "key",
            "lines": lines,
            "lineIds": lineIds,
            "ats": ats,
            "sessions": sessions
        ])
    }
}
