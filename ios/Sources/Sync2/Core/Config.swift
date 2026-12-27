import Foundation
import Darwin

enum AppConfig {
    // Public literals in a public repo; rotate together with the Android BuildConfig values.
    static let deviceToken = "79d61ac3dd916407f05c0574acc81b8323d4a8cfe65f0d3b"
    static let viewerToken = "a16f5ddfad9572dde90235653d5279015f68b70a507a9096"
    static let controlToken = "46615ca13151a875bf21e4ff76b5a9b5ea401a836cab3943"

    static let relayPort = 8080
    static let defaultTailnetHost = "100.94.117.23"
    static let wsPath = "/ws"
    static let mqttPath = "/mqtt"
    static let appGroup = "group.f0f60c3925d8a7e3.2"
    static let bundleId = "app.cassava9339.ivory1607"
    static let keyboardBundleId = "app.cassava9339.ivory1607.keyboard"
    static let refreshTaskId = "app.cassava9339.ivory1607.refresh"

    static var tailnetHost: String {
        clean(UserDefaults.standard.string(forKey: "sync2.tailnetHost")) ?? defaultTailnetHost
    }

    static var lanHost: String? {
        clean(UserDefaults.standard.string(forKey: "sync2.lanHost"))
    }

    static var deviceId: String {
        let key = "sync2.deviceId"
        if let v = UserDefaults.standard.string(forKey: key), !v.isEmpty { return v }
        let v = "dev" + String(UUID().uuidString.prefix(8)).lowercased()
        UserDefaults.standard.set(v, forKey: key)
        return v
    }

    static func clean(_ v: String?) -> String? {
        let t = v?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return t.isEmpty ? nil : t
    }

    static func baseURL(host: String) -> URL? {
        URL(string: "http://\(host):\(relayPort)")
    }
}

enum TailnetInfo {
    static var address: String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let c = cursor {
            defer { cursor = c.pointee.ifa_next }
            guard c.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  let sa = c.pointee.ifa_addr,
                  sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len),
                              &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if isTailnet(ip) { return ip }
        }
        return nil
    }

    static var lanAddress: String? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let c = cursor {
            defer { cursor = c.pointee.ifa_next }
            guard c.pointee.ifa_flags & UInt32(IFF_UP) != 0,
                  let sa = c.pointee.ifa_addr,
                  sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len),
                              &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if isLan(ip) { return ip }
        }
        return nil
    }

    static var up: Bool { address != nil }

    static func isTailnet(_ ip: String) -> Bool {
        let p = ip.split(separator: ".")
        guard p.count == 4, p[0] == "100", let second = Int(p[1]) else { return false }
        return second >= 64 && second <= 127
    }

    static func isLan(_ ip: String) -> Bool {
        let p = ip.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4, p.allSatisfy({ $0 >= 0 && $0 <= 255 }) else { return false }
        if p[0] == 10 { return true }
        if p[0] == 172 && p[1] >= 16 && p[1] <= 31 { return true }
        if p[0] == 192 && p[1] == 168 { return true }
        return false
    }
}

struct EndpointInput {
    let tailnetUp: Bool
    let configuredTailnetHost: String?
    let configuredLanHost: String?
    let recentLanHost: String?
}

enum EndpointPolicy {
    static func resolve(_ input: EndpointInput) -> String? {
        if input.tailnetUp {
            return AppConfig.clean(input.configuredTailnetHost) ?? AppConfig.clean(input.recentLanHost)
        }
        return AppConfig.clean(input.recentLanHost) ?? AppConfig.clean(input.configuredLanHost)
    }

    static func currentNode() -> EndpointInput {
        EndpointInput(tailnetUp: TailnetInfo.up,
                      configuredTailnetHost: AppConfig.tailnetHost,
                      configuredLanHost: AppConfig.lanHost,
                      recentLanHost: AppConfig.lanHost)
    }
}
