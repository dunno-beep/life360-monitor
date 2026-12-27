import Foundation
import UIKit
import CoreMotion
import Photos
import CallKit

final class BatteryPowerService: NSObject {
    var onBattery: (([String: Any]) -> Void)?
    var onPower: (([String: Any]) -> Void)?
    private var batteryEnabled = false
    private var powerEnabled = false
    private var started = false

    func apply(battery: Bool, power: Bool) {
        batteryEnabled = battery
        powerEnabled = power
        if battery || power {
            UIDevice.current.isBatteryMonitoringEnabled = true
            start()
        }
        if battery { emitBattery() } else { batteryEnabled = false }
        if power { emitPower() } else { powerEnabled = false }
    }

    private func start() {
        guard !started else { return }
        started = true
        let c = NotificationCenter.default
        c.addObserver(self, selector: #selector(batteryChanged), name: UIDevice.batteryLevelDidChangeNotification, object: nil)
        c.addObserver(self, selector: #selector(batteryChanged), name: UIDevice.batteryStateDidChangeNotification, object: nil)
        c.addObserver(self, selector: #selector(powerChanged), name: .NSProcessInfoPowerStateDidChange, object: nil)
        c.addObserver(self, selector: #selector(powerChanged), name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
    }

    @objc private func batteryChanged() { if batteryEnabled { emitBattery() } }
    @objc private func powerChanged() { if powerEnabled { emitPower() } }

    private func emitBattery() {
        let level = Int(max(0, UIDevice.current.batteryLevel) * 100)
        let charging = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        onBattery?(["type": "battery", "level": level, "charging": charging])
    }

    private func emitPower() {
        let p = ProcessInfo.processInfo
        let thermal: String
        switch p.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }
        let level = Int(max(0, UIDevice.current.batteryLevel) * 100)
        let charging = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        onPower?(["type": "power", "lowPower": p.isLowPowerModeEnabled, "thermal": thermal,
                  "level": level, "charging": charging])
    }
}

final class MotionService {
    var onMotion: (([String: Any]) -> Void)?
    private let manager = CMMotionActivityManager()
    private var running = false

    func apply(enabled: Bool) {
        if enabled { start() } else { stop() }
    }

    private func start() {
        guard !running, CMMotionActivityManager.isActivityAvailable() else { return }
        running = true
        manager.startActivityUpdates(to: .main) { [weak self] activity in
            guard let self, let activity else { return }
            let name: String
            if activity.walking { name = "walking" }
            else if activity.running { name = "running" }
            else if activity.automotive { name = "automotive" }
            else if activity.cycling { name = "cycling" }
            else if activity.stationary { name = "stationary" }
            else { name = "unknown" }
            self.onMotion?(["type": "motion", "activity": name])
        }
    }

    private func stop() {
        guard running else { return }
        running = false
        manager.stopActivityUpdates()
    }
}

final class PhotoLibraryService {
    var onPhoto: (([String: Any]) -> Void)?
    var onPhotoLoc: (([String: Any]) -> Void)?
    var onAlert: ((String, String, Bool) -> Void)?
    private var enabled = false
    private var timer: Timer?
    private var busy = false
    private var status: PermissionStatus {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        case .authorized: return .authorized
        case .limited: return .limited
        @unknown default: return .denied
        }
    }

    func requestIfNeeded() {
        guard PermissionPolicy.shouldRequest(status) else { return }
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in }
    }

    func apply(enabled: Bool) {
        self.enabled = enabled
        timer?.invalidate(); timer = nil
        if !enabled { return }
        requestIfNeeded()
        captureLatest()
        let interval = LowPowerPolicy.adjusted(interval: 300, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in self?.captureLatest() }
    }

    func captureLatest() {
        guard enabled, !busy, status == .authorized || status == .limited else { return }
        busy = true
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.fetchLimit = 1
        guard let asset = PHAsset.fetchAssets(with: .image, options: opts).firstObject else {
            busy = false; return
        }
        if let loc = asset.location {
            onPhotoLoc?(["type": "photoLoc", "lat": loc.coordinate.latitude,
                         "lon": loc.coordinate.longitude, "t": loc.timestamp.timeIntervalSince1970])
        }
        let req = PHImageRequestOptions()
        req.isSynchronous = false
        req.resizeMode = .fast
        req.deliveryMode = .fastFormat
        PHImageManager.default().requestImageDataAndOrientation(for: asset, options: req) { [weak self] data, _, _, info in
            guard let self else { return }
            defer { self.busy = false }
            if let cancelled = info?[PHImageCancelledKey] as? Bool, cancelled { return }
            guard let data, let image = UIImage(data: data), let jpeg = image.jpegData(compressionQuality: 0.55) else {
                self.onAlert?("Photos unavailable", "could not decode latest photo", false)
                return
            }
            self.onPhoto?(["type": "photo", "b64": jpeg.base64EncodedString()])
        }
    }
}

final class CallService: NSObject, CXCallObserverDelegate {
    var onEvent: (([String: Any]) -> Void)?
    var onCallRecording: ((Bool) -> Void)?
    private let observer = CXCallObserver()
    private var started = false
    private var logEnabled = true
    private var recordingEnabled = false
    private var calls: [UUID: (direction: String, started: TimeInterval)] = [:]

    func apply(logEnabled: Bool, recordingEnabled: Bool) {
        self.logEnabled = logEnabled
        self.recordingEnabled = recordingEnabled
        if !started {
            started = true
            observer.setDelegate(self, queue: .main)
            for call in observer.calls where !call.hasEnded { callChanged(call) }
        }
    }

    private func callChanged(_ call: CXCall) {
        let direction = call.isOutgoing ? "outgoing" : "incoming"
        let now = Date().timeIntervalSince1970
        if call.hasEnded {
            let start = calls.removeValue(forKey: call.uuid)?.started ?? now
            if logEnabled {
                onEvent?(["type": "call", "direction": direction, "state": "end",
                          "seconds": max(0, Int(now - start))])
            }
            onCallRecording?(false)
        } else if calls[call.uuid] == nil {
            calls[call.uuid] = (direction, now)
            if logEnabled {
                onEvent?(["type": "call", "direction": direction, "state": "start", "seconds": 0])
            }
            if recordingEnabled { onCallRecording?(true) }
        }
    }

    func callObserver(_ observer: CXCallObserver, callChanged call: CXCall) {
        self.callChanged(call)
    }
}
