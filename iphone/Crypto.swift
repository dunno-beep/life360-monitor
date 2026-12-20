import Foundation
import CryptoKit

enum Crypto {
    private static let master = SymmetricKey(data: SHA256.hash(data: Data(Config.token.utf8)))
    private static let lock = NSLock()
    private static var last: [UInt8: UInt64] = [:]
    private static let window: UInt64 = 1_000_000_000

    private static func derive(_ d: UInt8, _ n: UInt64) -> SymmetricKey {
        var salt = Data([d])
        withUnsafeBytes(of: n.bigEndian) { salt.append(contentsOf: $0) }
        return HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: salt,
                                      info: Data("l360.v2".utf8), outputByteCount: 32)
    }

    static func ensureTokenState() {
        lock.lock(); defer { lock.unlock() }
        let d = UserDefaults(suiteName: Config.appGroup)
        let digest = SHA256.hash(data: Data(Config.token.utf8))
        let tag = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        if let old = d?.string(forKey: "toktag"), old != tag {
            d?.removeObject(forKey: "ctr")
            for i in 0...3 { d?.removeObject(forKey: "rctr.\(i)") }
            if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                try? FileManager.default.removeItem(at: docs.appendingPathComponent("outbox.jsonl"))
            }
            last.removeAll()
        }
        d?.set(tag, forKey: "toktag")
    }

    static func seal(_ s: String, dir: UInt8 = 0) -> String? {
        lock.lock(); defer { lock.unlock() }
        let floor = UInt64((UserDefaults(suiteName: Config.appGroup)?.double(forKey: "ctr") ?? 0))
        let n = max(max((last[dir] ?? 0) + 1, floor + 1), UInt64(Date().timeIntervalSince1970 * 1000))
        last[dir] = n
        UserDefaults(suiteName: Config.appGroup)?.set(Double(n), forKey: "ctr")
        guard let d = s.data(using: .utf8),
              let b = try? AES.GCM.seal(d, using: derive(dir, n)),
              let c = b.combined else { return nil }
        var out = Data([dir])
        withUnsafeBytes(of: n.bigEndian) { out.append(contentsOf: $0) }
        out.append(c)
        return out.base64EncodedString()
    }

    static func open(_ b: String) -> String? {
        guard let raw = Data(base64Encoded: b), raw.count >= 37 else { return nil }
        let dir = raw[0]
        guard dir <= 3 else { return nil }
        let n = raw.subdata(in: 1..<9).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).bigEndian }
        lock.lock(); defer { lock.unlock() }
        let floor = UInt64((UserDefaults(suiteName: Config.appGroup)?.double(forKey: "rctr.\(dir)") ?? 0))
        let seen = max(last[dir] ?? 0, floor)
        guard n > seen || seen - n >= window else { return nil }
        guard let box = try? AES.GCM.SealedBox(combined: raw.dropFirst(9)),
              let p = try? AES.GCM.open(box, using: derive(dir, n)) else { return nil }
        last[dir] = max(seen, n)
        UserDefaults(suiteName: Config.appGroup)?.set(Double(last[dir] ?? n), forKey: "rctr.\(dir)")
        return String(data: p, encoding: .utf8)
    }

    static func isValidBinary(_ d: Data) -> Bool {
        let b = [UInt8](d)
        guard b.count > 1, b.count <= 4 * 1024 * 1024 else { return false }
        if b[0] == 0x01 {
            return b.count >= 5 && b[1] == 0xFF && b[2] == 0xD8 && b[b.count - 2] == 0xFF && b[b.count - 1] == 0xD9
        }
        if b[0] == 0x00 { return (b.count - 1) % 2 == 0 }
        return false
    }

    static func sealBinary(_ d: Data, dir: UInt8 = 2) -> Data? {
        guard dir == 2, isValidBinary(d) else { return nil }
        lock.lock(); defer { lock.unlock() }
        let floor = UInt64((UserDefaults(suiteName: Config.appGroup)?.double(forKey: "ctr") ?? 0))
        let n = max(max((last[dir] ?? 0) + 1, floor + 1), UInt64(Date().timeIntervalSince1970 * 1000))
        last[dir] = n
        UserDefaults(suiteName: Config.appGroup)?.set(Double(n), forKey: "ctr")
        guard let b = try? AES.GCM.seal(d, using: derive(dir, n)), let c = b.combined else { return nil }
        var out = Data([dir])
        withUnsafeBytes(of: n.bigEndian) { out.append(contentsOf: $0) }
        out.append(c)
        return out
    }

    static func sealClip(_ d: Data, name: String) -> Data? {
        let k = HKDF<SHA256>.deriveKey(inputKeyMaterial: master, salt: Data(("clip:" + name).utf8),
                                       info: Data("l360.clip".utf8), outputByteCount: 32)
        return (try? AES.GCM.seal(d, using: k))?.combined
    }
}
