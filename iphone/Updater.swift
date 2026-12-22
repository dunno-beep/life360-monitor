import Foundation
import UIKit

enum Updater {
    private static let pages = "https://dunno-beep.github.io/life360-monitor/"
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
        guard force || Date().timeIntervalSince(lastCheck) > 86_400 else { return }
        guard let u = URL(string: pages + "version-ios.txt") else { return }
        var r = URLRequest(url: u)
        r.timeoutInterval = 10
        r.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: r) { d, _, _ in
            guard let d, let s = String(data: d, encoding: .utf8),
                  let remote = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
            lastCheck = Date()
            guard remote > build else { return }
            pending = remote
            HealthMon.fail(.pushAlerts, UpdateBanner.text(installed: build, offered: remote))
            DispatchQueue.main.async { openPending() }
        }.resume()
    }
}
