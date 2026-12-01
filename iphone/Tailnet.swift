import Foundation
import UIKit

enum Tailnet {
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

    static var up: Bool { address != nil }

    static func open() {
        guard let u = URL(string: "tailscale://") else { return }
        DispatchQueue.main.async { UIApplication.shared.open(u) }
    }

    private static func isTailnet(_ ip: String) -> Bool {
        let p = ip.split(separator: ".")
        guard p.count == 4, p[0] == "100", let second = Int(p[1]) else { return false }
        return second >= 64 && second <= 127   // 100.64.0.0/10
    }
}
