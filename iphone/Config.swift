import Foundation
import CryptoKit

enum Config {
    static let appGroup = "group.f0f60c3925d8a7e3.1"

    /// Reserved for a future App Group phase. App Groups are intentionally not
    /// enabled in current signing/builds; do not rely on cross-process sharing
    /// yet (extensions keep their own defaults and post over HTTP). Callers
    /// must tolerate the suite being isolated and fall back to `.standard`.
    static var shared: UserDefaults { UserDefaults(suiteName: appGroup) ?? .standard }

    static let token   = "400e8558139a0b34f7fdddb772040c0d6d4ba53f0e790367"
    static let viewer  = "675025e1ac34f0e5ef360aaa6c2f7b6d959287e34c005eae"
    static let control = "7f8ae455d8ea36a31a4c0ffbda0011aa954b779c1b088a5d"

    static let tokenHash: String = {
        let h = SHA256.hash(data: Data(token.utf8))
        return h.prefix(8).map { String(format: "%02x", $0) }.joined()
    }()

    static let relayHost = "100.94.117.23"
    static let relayPort = 8080

    static var host: String {
        get { UserDefaults(suiteName: appGroup)?.string(forKey: "relayHost") ?? relayHost }
        set {
            let v = newValue.trimmingCharacters(in: .whitespaces)
            let d = UserDefaults(suiteName: appGroup)
            if v.isEmpty { d?.removeObject(forKey: "relayHost") } else { d?.set(v, forKey: "relayHost") }
        }
    }

    static var syncAppOnly: Bool { Bundle.main.object(forInfoDictionaryKey: "SyncAppOnly") as? Bool ?? false }

    static var hasStoredCredential: Bool {
        let d = UserDefaults(suiteName: appGroup)
        return !(d?.string(forKey: "relayHost") ?? "").trimmingCharacters(in: .whitespaces).isEmpty
            || !(d?.string(forKey: "enrollmentToken") ?? "").isEmpty
    }

    static var lanHost: String? {
        get { UserDefaults(suiteName: appGroup)?.string(forKey: "lanHost") }
        set {
            let v = newValue?.trimmingCharacters(in: .whitespaces) ?? ""
            let d = UserDefaults(suiteName: appGroup)
            if v.isEmpty { d?.removeObject(forKey: "lanHost") } else { d?.set(v, forKey: "lanHost") }
        }
    }

    static let brokerHost = "broker.emqx.io"
    static let brokerPort = 8084
    static let brokerPath = "/mqtt"

    private static let ns: String = {
        let h = SHA256.hash(data: Data(token.utf8))
        return h.map { String(format: "%02x", $0) }.joined().prefix(24).description
    }()

    static let upTopic   = "l360/\(ns)/up"
    static let downTopic = "l360/\(ns)/down"
    static let binTopic  = "l360/\(ns)/bin"
}
