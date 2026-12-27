import Foundation
import CryptoKit

enum MediaChunkError: Error, Equatable {
    case empty
    case oversize
    case corrupt
    case hashMismatch
    case mismatch
}

struct MediaChunkInfo: Equatable {
    let blobId: String
    let seq: Int
    let total: Int
    let sha256: String
    let chunkSha256: String
    let kind: String
    let name: String
    let seconds: Double
    let bytes: Int
    let data: Data

    func jsonObject() -> [String: Any] {
        ["type": "media", "action": "chunk", "blobId": blobId, "seq": seq, "total": total,
         "sha256": sha256, "chunkSha256": chunkSha256, "kind": kind, "name": name,
         "seconds": seconds, "bytes": bytes, "b64": data.base64EncodedString()]
    }
}

enum MediaChunkCore {
    static let maxChunkBytes = 256 * 1024
    static let maxChunks = 256
    static let maxBlobBytes = maxChunkBytes * maxChunks
    static let maxAttempts = 5
    static let retryBackoffs: [TimeInterval] = [0.5, 1, 2, 4, 8]

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func chunks(sealed: Data, blobId: String, kind: String, name: String, seconds: Double) throws
        -> (sha256: String, total: Int, bytes: Int, chunks: [MediaChunkInfo]) {
        guard !sealed.isEmpty else { throw MediaChunkError.empty }
        guard sealed.count <= maxBlobBytes else { throw MediaChunkError.oversize }
        let whole = sha256Hex(sealed)
        let total = (sealed.count + maxChunkBytes - 1) / maxChunkBytes
        var out: [MediaChunkInfo] = []
        out.reserveCapacity(total)
        for seq in 0..<total {
            let start = seq * maxChunkBytes
            let end = min(sealed.count, start + maxChunkBytes)
            let chunk = sealed.subdata(in: start..<end)
            out.append(MediaChunkInfo(blobId: blobId, seq: seq, total: total, sha256: whole,
                                      chunkSha256: sha256Hex(chunk), kind: kind, name: name,
                                      seconds: seconds, bytes: sealed.count, data: chunk))
        }
        return (whole, total, sealed.count, out)
    }

    static func syncObject(blobId: String, kind: String, name: String, seconds: Double,
                           sealed: Data) throws -> [String: Any] {
        guard !sealed.isEmpty else { throw MediaChunkError.empty }
        guard sealed.count <= maxBlobBytes else { throw MediaChunkError.oversize }
        let total = (sealed.count + maxChunkBytes - 1) / maxChunkBytes
        return ["type": "media", "action": "sync", "blobId": blobId, "total": total,
                "sha256": sha256Hex(sealed), "bytes": sealed.count, "kind": kind, "name": name,
                "seconds": seconds]
    }
}

struct MediaRetryPolicy {
    let maxAttempts: Int
    let backoffs: [TimeInterval]

    init(maxAttempts: Int = MediaChunkCore.maxAttempts, backoffs: [TimeInterval] = MediaChunkCore.retryBackoffs) {
        self.maxAttempts = max(1, maxAttempts)
        self.backoffs = backoffs
    }

    func delay(afterFailure failureNumber: Int) -> TimeInterval? {
        guard failureNumber >= 1, failureNumber < maxAttempts else { return nil }
        let idx = min(failureNumber - 1, max(0, backoffs.count - 1))
        return backoffs.isEmpty ? 0 : backoffs[idx]
    }
}

struct MediaManifest: Codable, Equatable {
    var blobId: String
    var kind: String
    var name: String
    var seconds: Double
    var sha256: String
    var total: Int
    var bytes: Int
    var acked: [Int]
    var sourceFile: String?
}

final class MediaManifestStore {
    let dir: URL
    private let fm = FileManager.default

    init(dir: URL) {
        self.dir = dir
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func manifestURL(_ blobId: String) -> URL { dir.appendingPathComponent("\(blobId).manifest.json") }
    func sealedURL(_ blobId: String) -> URL { dir.appendingPathComponent("\(blobId).sealed") }
    func sourceURL(_ blobId: String) -> URL { dir.appendingPathComponent("\(blobId).src") }

    func save(_ manifest: MediaManifest) throws {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(manifest)
        try data.write(to: manifestURL(manifest.blobId), options: .atomic)
    }

    func load() -> [MediaManifest] {
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return [] }
        var out: [MediaManifest] = []
        for name in names where name.hasSuffix(".manifest.json") {
            let url = dir.appendingPathComponent(name)
            if let data = try? Data(contentsOf: url), let m = try? JSONDecoder().decode(MediaManifest.self, from: data) {
                out.append(m)
            }
        }
        return out.sorted { $0.blobId < $1.blobId }
    }

    func saveSealed(_ sealed: Data, blobId: String) throws {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try sealed.write(to: sealedURL(blobId), options: .atomic)
    }

    func loadSealed(blobId: String) -> Data? {
        try? Data(contentsOf: sealedURL(blobId))
    }

    func delete(blobId: String, sourceFile: String?) {
        try? fm.removeItem(at: manifestURL(blobId))
        try? fm.removeItem(at: sealedURL(blobId))
        if let sourceFile { try? fm.removeItem(atPath: sourceFile) }
    }
}
