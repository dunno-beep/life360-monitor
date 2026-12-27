import Foundation
import UIKit

enum LocWatchCore {
    static let tickSeconds: TimeInterval = 20
    static let offlineNeeded = 3
    static let cooldown: TimeInterval = 120
    static let silenceLimit: TimeInterval = 600
    static let maxPerHour = 6
    static let burstSeconds: TimeInterval = 45
    static let burstSecondsLowPower: TimeInterval = 20
    static let batteryFloor = 15

    static func shouldBurst(enabled: Bool, inWindow: Bool, micOn: Bool, listening: Bool,
                            callHold: Bool, alwaysOn: Bool, online: Bool,
                            offlineStreak: Int, silentFor: TimeInterval,
                            sinceLastBurst: TimeInterval, burstsThisHour: Int,
                            lowPower: Bool, charging: Bool, batteryLevel: Int) -> Bool {
        let micAllowed = micOn || alwaysOn
        _ = micAllowed
        guard enabled, inWindow, !listening, !callHold else { return false }
        guard burstsThisHour < maxPerHour, sinceLastBurst >= cooldown else { return false }
        if !charging, batteryLevel >= 0, batteryLevel <= batteryFloor { return false }
        let offlineTrigger = !online && offlineStreak >= offlineNeeded
        let silenceTrigger = online && silentFor >= silenceLimit
        return offlineTrigger || silenceTrigger
    }

    static func burstSeconds(lowPower: Bool) -> TimeInterval {
        lowPower ? burstSecondsLowPower : burstSeconds
    }
}

final class LocWatch {
    static let shared = LocWatch()
    private var timer: Timer?
    private var offlineStreak = 0
    private var lastBurst = Date(timeIntervalSince1970: 0)
    private var hourStart = Date()
    private var burstsThisHour = 0
    private var silentSince = Date()

    func boot() {
        guard timer == nil else { return }
        silentSince = Date()
        timer = Timer.scheduledTimer(withTimeInterval: LocWatchCore.tickSeconds,
                                     repeats: true) { [weak self] _ in self?.tick() }
    }

    func stop() { timer?.invalidate(); timer = nil }

    func noteLocation() { silentSince = Date() }

    private func tick() {
        let now = Date()
        if now.timeIntervalSince(hourStart) >= 3600 { hourStart = now; burstsThisHour = 0 }
        let online = Reachability.online
        offlineStreak = online ? 0 : offlineStreak + 1
        UIDevice.current.isBatteryMonitoringEnabled = true
        let level = Int(UIDevice.current.batteryLevel * 100)
        let charging = UIDevice.current.batteryState != .unplugged
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        guard LocWatchCore.shouldBurst(
            enabled: Settings.shared.isOn(.locWatch),
            inWindow: Settings.shared.inWindow(),
            micOn: Settings.shared.isOn(.mic),
            listening: MicGate.shared.listening,
            callHold: MicGate.shared.callHold,
            alwaysOn: MicGate.shared.mode == .always,
            online: online,
            offlineStreak: offlineStreak,
            silentFor: now.timeIntervalSince(silentSince),
            sinceLastBurst: now.timeIntervalSince(lastBurst),
            burstsThisHour: burstsThisHour,
            lowPower: lowPower,
            charging: charging,
            batteryLevel: level
        ) else { return }
        fire(online: online, lowPower: lowPower)
    }

    private func fire(online: Bool, lowPower: Bool) {
        lastBurst = Date()
        burstsThisHour += 1
        offlineStreak = 0
        let seconds = LocWatchCore.burstSeconds(lowPower: lowPower)
        let tag = online ? "locgap" : "net"
        Diag.log("loc burst start")
        Diag.log("locwatch burst tag=\(tag) s=\(Int(seconds)) online=\(online)")
        if Settings.shared.isOn(.mic) {
            Clips.shared.force = true
            MicGate.shared.listen(seconds: seconds, tag: tag)
        }
        Relay.shared.sendJSON(["type": "alert",
                               "title": online ? "Location gap - recording" : "Offline - recording",
                               "reason": "\(Int(seconds))s queued", "feature": "location",
                               "ok": true, "push": Settings.shared.isOn(.pushAlerts),
                               "at": Date().timeIntervalSince1970])
    }
}
