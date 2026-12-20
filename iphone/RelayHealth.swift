import Foundation
import UIKit

final class RelayHealth {
    static let shared = RelayHealth()
    private var timer: Timer?
    private var fails = 0
    private var asked = Date(timeIntervalSince1970: 0)
    var state = "unknown"

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.check() }
        check()
    }

    func stop() { timer?.invalidate(); timer = nil; fails = 0; state = "off" }

    func check() {
        guard Settings.shared.isOn(.relayWatchdog) else { state = "off"; return }
        guard let ok = TransportRuntime.shared.state.lastProbe else { state = "unknown"; return }
        if ok {
            fails = 0
            if state != "up" { state = "up"; HealthMon.ok(.relayWatchdog) }
            return
        }
        fails += 1
        state = "down \(fails)"
        if fails == 1 || fails % 10 == 0 {
            HealthMon.fail(.relayWatchdog, "Relay not answering (\(fails))")
        }
        guard fails >= 2, Date().timeIntervalSince(asked) > 60 else { return }
        asked = Date()
        Relay.shared.sendJSON(["type": "cmd", "cmd": "relayUp",
                               "feature": "relayWatchdog", "fails": fails,
                               "at": Date().timeIntervalSince1970], log: false)
    }
}
