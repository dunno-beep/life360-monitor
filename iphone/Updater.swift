import Foundation

func parseChannel(_ text: String?) -> Int? {
    guard let text else { return nil }
    var s = text.replacingOccurrences(of: "\u{FEFF}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
    if let dot = s.firstIndex(of: ".") {
        let frac = s[s.index(after: dot)...]
        guard !frac.isEmpty, frac.allSatisfy({ $0 == "0" }) else { return nil }
        s = String(s[..<dot])
    }
    guard !s.isEmpty, s.count <= 9, s.allSatisfy({ ch in
        ch.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
    }), let n = Int(s), n >= 1, n <= 999_999_999 else { return nil }
    return n
}

#if canImport(UIKit)
import UIKit
enum Updater {
    private static let pages = "https://dunno-beep.github.io/life360-monitor/"
    private static let minCheckInterval: TimeInterval = 6 * 3600
    private static var lastCheck = Date(timeIntervalSince1970: 0)
    private(set) static var pending = 0

    static func openPending() {
        guard pending > 0, UIApplication.shared.applicationState == .active else { return }
        pending = 0
        guard let i = URL(string: "itms-services://?action=download-manifest&url=" + pages + "manifest.plist") else { return }
        UIApplication.shared.open(i)
    }

    static var build: Int {
        Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0
    }

    static func check(force: Bool) {
        guard force || Date().timeIntervalSince(lastCheck) >= minCheckInterval else { return }
        guard let u = URL(string: pages + "version-ios.txt") else { return }
        fetch(u, retry: true) { d in
            guard let d, let s = String(data: d, encoding: .utf8),
                  let remote = parseChannel(s) else { return }
            lastCheck = Date()
            guard remote > build else { return }
            pending = remote
            HealthMon.fail(.pushAlerts, "Update \(remote) available")
            DispatchQueue.main.async { openPending() }
        }
    }

    private static func fetch(_ url: URL, retry: Bool, completion: @escaping (Data?) -> Void) {
        var r = URLRequest(url: url)
        r.timeoutInterval = 10
        r.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: r) { d, resp, err in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 200
            let transportError = err != nil || d == nil || !(200...299).contains(status)
            if transportError {
                if retry { fetch(url, retry: false, completion: completion) }
                else { completion(nil) }
                return
            }
            completion(d)
        }.resume()
    }
}
#endif
