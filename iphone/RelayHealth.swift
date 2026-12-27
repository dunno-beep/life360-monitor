import Foundation
import UIKit

final class RelayHealth {
    static let shared = RelayHealth()
    private var timer: Timer?
    private var fails = 0
    private var asked = Date(timeIntervalSince1970: 0)
    private var saidTailnet = Date(timeIntervalSince1970: 0)
    var state = "unknown"

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.check() }
        check()
    }

    func stop() { timer?.invalidate(); timer = nil; fails = 0; state = "off" }

    func check() {
        guard Settings.shared.isOn(.relayWatchdog) else { state = "off"; return }
        guard Tailnet.up else {
            state = "no tailnet"
            if Date().timeIntervalSince(saidTailnet) > 300 {
                saidTailnet = Date()
                HealthMon.fail(.relayWatchdog, "Tailscale is not connected")
            }
            return
        }
        probe { [weak self] ok in
            guard let self else { return }
            if ok {
                self.fails = 0
                if self.state != "up" { self.state = "up"; HealthMon.ok(.relayWatchdog) }
                return
            }
            self.fails += 1
            self.state = "down \(self.fails)"
            if self.fails == 1 || self.fails % 10 == 0 {
                HealthMon.fail(.relayWatchdog, "Relay not answering (\(self.fails))")
            }
            guard self.fails >= 2, Date().timeIntervalSince(self.asked) > 60 else { return }
            self.asked = Date()
            Relay.shared.sendJSON(["type": "cmd", "cmd": "relayUp",
                                   "feature": "relayWatchdog", "fails": self.fails,
                                   "at": Date().timeIntervalSince1970], log: false)
        }
    }

    private func probe(_ done: @escaping (Bool) -> Void) {
        let target = Tailnet.up ? Config.host : (Config.lanHostFresh ?? Config.host)
        guard let u = URL(string: "http://\(target):\(Config.relayPort)/health") else { done(false); return }
        var r = URLRequest(url: u)
        r.timeoutInterval = 3
        r.setValue("Bearer \(Config.viewer)", forHTTPHeaderField: "Authorization")
        r.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: r) { _, resp, err in
            let ok = err == nil && (resp as? HTTPURLResponse)?.statusCode == 200
            Diag.log("probe " + target + " -> " + (ok ? "ok" : "fail"))
            DispatchQueue.main.async { done(ok) }
        }.resume()
    }
}
