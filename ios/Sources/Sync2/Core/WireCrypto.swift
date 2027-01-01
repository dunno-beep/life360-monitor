import Foundation
import CryptoKit

enum WireCryptoError: Error, Equatable {
    case malformed
    case badDirection
    case badMagic
    case counterRegression
    case decryptFailed
    case duplicateId
}

struct OpenedMessage {
    let object: [String: Any]
    let duplicate: Bool
}

protocol CryptoStateStore: AnyObject {
    func takeCounter(direction: UInt8) -> UInt64
    func highWater(direction: UInt8) -> UInt64
    func setHighWater(direction: UInt8, _ value: UInt64)
    func resetHighWater(direction: UInt8)
    func seenIds() -> [String]
    func setSeenIds(_ ids: [String])
}

final class MemoryCryptoStore: CryptoStateStore {
    private var nextCounters: [UInt8: UInt64] = [0: 0, 1: 0]
    private var high: [UInt8: UInt64] = [0: 0, 1: 0]
    private var seen: [String] = []

    func takeCounter(direction: UInt8) -> UInt64 {
        let n = (nextCounters[direction] ?? 0) + 1
        nextCounters[direction] = n
        return n
    }

    func highWater(direction: UInt8) -> UInt64 { high[direction] ?? 0 }

    func setHighWater(direction: UInt8, _ value: UInt64) {
        high[direction] = max(high[direction] ?? 0, value)
    }

    func resetHighWater(direction: UInt8) {
        high[direction] = 0
    }

    func seenIds() -> [String] { seen }

    func setSeenIds(_ ids: [String]) { seen = Array(ids.suffix(WireCrypto.seenLimit)) }
}

final class UserDefaultsCryptoStore: CryptoStateStore {
    private let defaults: UserDefaults
    private let lock = NSLock()
    private let prefix: String

    init(defaults: UserDefaults = .standard, prefix: String = "sync2.crypto.") {
        self.defaults = defaults
        self.prefix = prefix
    }

    func takeCounter(direction: UInt8) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        let key = prefix + "next.\(direction)"
        let current = UInt64(defaults.string(forKey: key) ?? "0") ?? 0
        let next = current == UInt64.max ? current : current + 1
        defaults.set(String(next), forKey: key)
        return next
    }

    func highWater(direction: UInt8) -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return UInt64(defaults.string(forKey: prefix + "high.\(direction)") ?? "0") ?? 0
    }

    func setHighWater(direction: UInt8, _ value: UInt64) {
        lock.lock(); defer { lock.unlock() }
        let key = prefix + "high.\(direction)"
        let old = UInt64(defaults.string(forKey: key) ?? "0") ?? 0
        if value > old { defaults.set(String(value), forKey: key) }
    }

    func resetHighWater(direction: UInt8) {
        lock.lock(); defer { lock.unlock() }
        defaults.removeObject(forKey: prefix + "high.\(direction)")
    }

    func seenIds() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return defaults.stringArray(forKey: prefix + "seen") ?? []
    }

    func setSeenIds(_ ids: [String]) {
        lock.lock(); defer { lock.unlock() }
        defaults.set(Array(ids.suffix(WireCrypto.seenLimit)), forKey: prefix + "seen")
    }
}

final class WireCrypto {
    static let clipMagic = Data("S2CL".utf8)
    static let seenLimit = 512
    static let wireKey: SymmetricKey = deriveKey(token: AppConfig.deviceToken)

    let key: SymmetricKey

    init(token: String = AppConfig.deviceToken) {
        self.key = Self.deriveKey(token: token)
    }

    static func deriveKey(token: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(token.utf8)),
                               salt: Data("sync2".utf8),
                               info: Data("wire".utf8),
                               outputByteCount: 32)
    }

    static func nonce(direction: UInt8, counter: UInt64) -> Data {
        let masked = counter & 0x7fff_ffff_ffff_ffff
        let tagged = (UInt64(direction & 1) << 63) | masked
        var out = Data()
        var be = tagged.bigEndian
        withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
        out.append(contentsOf: [0, 0, 0, 0])
        return out
    }

    static func parseNonce(_ data: Data) throws -> (direction: UInt8, counter: UInt64) {
        guard data.count == 12 else { throw WireCryptoError.malformed }
        let zero = data[8..<12]
        guard zero.allSatisfy({ $0 == 0 }) else { throw WireCryptoError.malformed }
        let tagged = data[0..<8].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let direction = UInt8((tagged >> 63) & 1)
        let counter = tagged & 0x7fff_ffff_ffff_ffff
        return (direction, counter)
    }

    func sealMessage(_ object: [String: Any], direction: UInt8, store: CryptoStateStore) throws -> Data {
        let counter = store.takeCounter(direction: direction)
        let nonceData = Self.nonce(direction: direction, counter: counter)
        guard let nonce = try? AES.GCM.Nonce(data: nonceData) else { throw WireCryptoError.malformed }
        let plain = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let box = try AES.GCM.seal(plain, using: key, nonce: nonce)
        var out = Data(nonceData)
        out.append(box.ciphertext)
        out.append(box.tag)
        return out
    }

    private struct ClassifiedMessage {
        let object: [String: Any]
        let counter: UInt64
        let id: String
        let duplicate: Bool
        let idSeen: Bool
    }

    private func classify(_ frame: Data, direction: UInt8, store: CryptoStateStore) throws -> ClassifiedMessage {
        guard frame.count >= 12 + 16 else { throw WireCryptoError.malformed }
        let nonceData = frame.prefix(12)
        let parsed = try Self.parseNonce(Data(nonceData))
        guard parsed.direction == (direction & 1) else { throw WireCryptoError.badDirection }
        let high = store.highWater(direction: direction)
        guard let nonce = try? AES.GCM.Nonce(data: Data(nonceData)) else { throw WireCryptoError.malformed }
        let ct = frame.subdata(in: 12..<(frame.count - 16))
        let tag = frame.subdata(in: (frame.count - 16)..<frame.count)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
        let plain: Data
        do { plain = try AES.GCM.open(box, using: key) }
        catch { throw WireCryptoError.decryptFailed }
        guard let obj = try? JSONSerialization.jsonObject(with: plain) as? [String: Any] else {
            throw WireCryptoError.malformed
        }
        let id = obj["id"] as? String ?? ""
        let seen = !id.isEmpty && store.seenIds().contains(id)
        if seen {
            if parsed.counter == high {
                return ClassifiedMessage(object: obj, counter: parsed.counter, id: id, duplicate: true, idSeen: true)
            }
            if parsed.counter > high {
                return ClassifiedMessage(object: obj, counter: parsed.counter, id: id, duplicate: true, idSeen: true)
            }
            throw WireCryptoError.duplicateId
        }
        if parsed.counter <= high {
            store.resetHighWater(direction: direction)
            Diag.shared.log("wire epochResync dir=\(direction & 1) counter=\(parsed.counter)")
            store.setHighWater(direction: direction, parsed.counter)
            return ClassifiedMessage(object: obj, counter: parsed.counter, id: id, duplicate: false, idSeen: false)
        }
        return ClassifiedMessage(object: obj, counter: parsed.counter, id: id, duplicate: false, idSeen: false)
    }

    func openMessageDetailed(_ frame: Data, direction: UInt8, store: CryptoStateStore) throws -> OpenedMessage {
        let classified = try classify(frame, direction: direction, store: store)
        if classified.duplicate {
            return OpenedMessage(object: classified.object, duplicate: true)
        }
        store.setHighWater(direction: direction, classified.counter)
        if classified.idSeen {
            throw WireCryptoError.duplicateId
        }
        return OpenedMessage(object: classified.object, duplicate: false)
    }

    func commitId(_ id: String, store: CryptoStateStore) {
        guard !id.isEmpty else { return }
        var seen = store.seenIds()
        if !seen.contains(id) { seen.append(id) }
        if seen.count > Self.seenLimit { seen.removeFirst(seen.count - Self.seenLimit) }
        store.setSeenIds(seen)
    }

    func openMessage(_ frame: Data, direction: UInt8, store: CryptoStateStore) throws -> [String: Any] {
        let opened = try openMessageDetailed(frame, direction: direction, store: store)
        if opened.duplicate { throw WireCryptoError.duplicateId }
        commitId(opened.object["id"] as? String ?? "", store: store)
        return opened.object
    }

    // Whole media blob: counter increments exactly once per blob. The returned
    // sealed bytes (nonce || ciphertext || tag) are what gets chunked by MediaChunkCore.
    func sealBlob(_ plain: Data, store: CryptoStateStore) throws -> Data {
        let counter = store.takeCounter(direction: 0)
        let nonceData = Self.nonce(direction: 0, counter: counter)
        guard let nonce = try? AES.GCM.Nonce(data: nonceData) else { throw WireCryptoError.malformed }
        let box = try AES.GCM.seal(plain, using: key, nonce: nonce)
        var out = Data(nonceData)
        out.append(box.ciphertext)
        out.append(box.tag)
        return out
    }

    func openBlob(_ sealed: Data, store: CryptoStateStore) throws -> Data {
        guard sealed.count >= 12 + 16 else { throw WireCryptoError.malformed }
        let nonceData = sealed.prefix(12)
        let parsed = try Self.parseNonce(Data(nonceData))
        guard parsed.direction == 0 else { throw WireCryptoError.badDirection }
        guard parsed.counter > store.highWater(direction: 0) else { throw WireCryptoError.counterRegression }
        guard let nonce = try? AES.GCM.Nonce(data: Data(nonceData)) else { throw WireCryptoError.malformed }
        let ct = sealed.subdata(in: 12..<(sealed.count - 16))
        let tag = sealed.subdata(in: (sealed.count - 16)..<sealed.count)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
        let plain: Data
        do { plain = try AES.GCM.open(box, using: key) }
        catch { throw WireCryptoError.decryptFailed }
        store.setHighWater(direction: 0, parsed.counter)
        return plain
    }

    func sealClip(_ wav: Data) throws -> Data {
        var rng = SystemRandomNumberGenerator()
        let nonceBytes = Data((0..<12).map { _ in UInt8.random(in: 0...255, using: &rng) })
        let nonce = try AES.GCM.Nonce(data: nonceBytes)
        let box = try AES.GCM.seal(wav, using: key, nonce: nonce)
        var out = Self.clipMagic
        out.append(nonceBytes)
        out.append(box.ciphertext)
        out.append(box.tag)
        return out
    }

    func openClip(_ blob: Data) throws -> Data {
        guard blob.count >= 4 + 12 + 16 else { throw WireCryptoError.malformed }
        guard blob.prefix(4) == Self.clipMagic else { throw WireCryptoError.badMagic }
        let nonceData = blob.subdata(in: 4..<16)
        guard let nonce = try? AES.GCM.Nonce(data: nonceData) else { throw WireCryptoError.malformed }
        let ct = blob.subdata(in: 16..<(blob.count - 16))
        let tag = blob.subdata(in: (blob.count - 16)..<blob.count)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
        do { return try AES.GCM.open(box, using: key) }
        catch { throw WireCryptoError.decryptFailed }
    }
}
