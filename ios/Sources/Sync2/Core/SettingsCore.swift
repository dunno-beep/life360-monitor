import Foundation

enum FeatureKey: String, CaseIterable, Codable {
    case location, geofence, schedule, mic, camera, keylog
    case callLog, callRec, clips, liveStream, liveCamera
    case battery, power, motion, photoLoc, photos, clipboard
    case alerts, storeAndForward, watchdog, relayWatchdog

    var defaultOn: Bool {
        switch self {
        case .location, .geofence, .mic, .camera, .keylog, .callLog, .clips,
             .battery, .power, .motion, .photoLoc, .clipboard, .alerts, .storeAndForward,
             .watchdog, .relayWatchdog:
            return true
        case .schedule, .callRec, .liveStream, .liveCamera, .photos:
            return false
        }
    }
}

protocol FeatureStore: AnyObject {
    func bool(forKey key: String) -> Bool?
    func set(_ value: Bool, forKey key: String)
}

final class UserDefaultsFeatureStore: FeatureStore {
    let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    func bool(forKey key: String) -> Bool? {
        guard defaults.object(forKey: key) != nil else { return nil }
        return defaults.bool(forKey: key)
    }
    func set(_ value: Bool, forKey key: String) { defaults.set(value, forKey: key) }
}

final class MemoryFeatureStore: FeatureStore {
    var map: [String: Bool] = [:]
    func bool(forKey key: String) -> Bool? { map[key] }
    func set(_ value: Bool, forKey key: String) { map[key] = value }
}

struct FeatureHandlers {
    var location: ((Bool) -> Void)?
    var geofence: ((Bool) -> Void)?
    var schedule: ((Bool) -> Void)?
    var mic: ((Bool) -> Void)?
    var camera: ((Bool) -> Void)?
    var keylog: ((Bool) -> Void)?
    var callLog: ((Bool) -> Void)?
    var callRec: ((Bool) -> Void)?
    var clips: ((Bool) -> Void)?
    var liveStream: ((Bool) -> Void)?
    var liveCamera: ((Bool) -> Void)?
    var battery: ((Bool) -> Void)?
    var power: ((Bool) -> Void)?
    var motion: ((Bool) -> Void)?
    var photoLoc: ((Bool) -> Void)?
    var photos: ((Bool) -> Void)?
    var clipboard: ((Bool) -> Void)?
    var alerts: ((Bool) -> Void)?
    var storeAndForward: ((Bool) -> Void)?
    var watchdog: ((Bool) -> Void)?
    var relayWatchdog: ((Bool) -> Void)?
}

final class SettingsController {
    let store: FeatureStore
    var handlers = FeatureHandlers()
    private var values: [String: Bool] = [:]
    private let lock = NSLock()

    init(store: FeatureStore = UserDefaultsFeatureStore()) {
        self.store = store
        for k in FeatureKey.allCases {
            let stored = store.bool(forKey: "f." + k.rawValue)
            values[k.rawValue] = stored ?? k.defaultOn
        }
    }

    func isOn(_ key: FeatureKey) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return values[key.rawValue] ?? key.defaultOn
    }

    func set(_ key: FeatureKey, _ on: Bool, applyNow: Bool = true) {
        lock.lock()
        values[key.rawValue] = on
        lock.unlock()
        store.set(on, forKey: "f." + key.rawValue)
        if applyNow { apply(key) }
    }

    func snapshot() -> [String: Bool] {
        lock.lock(); defer { lock.unlock() }
        return values
    }

    func applyAll() {
        for k in FeatureKey.allCases { apply(k) }
    }

    func apply(_ key: FeatureKey) {
        let on = isOn(key)
        switch key {
        case .location: handlers.location?(on)
        case .geofence: handlers.geofence?(on)
        case .schedule: handlers.schedule?(on)
        case .mic: handlers.mic?(on)
        case .camera: handlers.camera?(on)
        case .keylog: handlers.keylog?(on)
        case .callLog: handlers.callLog?(on)
        case .callRec: handlers.callRec?(on)
        case .clips: handlers.clips?(on)
        case .liveStream: handlers.liveStream?(on)
        case .liveCamera: handlers.liveCamera?(on)
        case .battery: handlers.battery?(on)
        case .power: handlers.power?(on)
        case .motion: handlers.motion?(on)
        case .photoLoc: handlers.photoLoc?(on)
        case .photos: handlers.photos?(on)
        case .clipboard: handlers.clipboard?(on)
        case .alerts: handlers.alerts?(on)
        case .storeAndForward: handlers.storeAndForward?(on)
        case .watchdog: handlers.watchdog?(on)
        case .relayWatchdog: handlers.relayWatchdog?(on)
        }
    }
}

enum PermissionStatus: Equatable {
    case notDetermined, denied, restricted, authorized, limited
}

enum PermissionPolicy {
    static func shouldRequest(_ status: PermissionStatus) -> Bool {
        status == .notDetermined
    }
}

enum MicMode: String, CaseIterable {
    case onDemand, voiceTrigger, burst, always
}

enum MicState: String, Equatable {
    case idle, arming, live, stopping
}

enum MicEvent: Equatable {
    case listen
    case activated
    case activationFailed(reason: String)
    case stop
    case stopped
    case engineFailed(reason: String)
}

enum MicInputFormatValidator {
    static func isValid(sampleRate: Double, channels: Int) -> Bool {
        sampleRate.isFinite && sampleRate > 0 && channels > 0
    }
}

struct MicSnapshot: Equatable {
    let state: MicState
    let on: Bool
    let engine: Bool
    let mode: MicMode
    let startedAt: TimeInterval

    init(state: MicState, on: Bool, engine: Bool, mode: MicMode, startedAt: TimeInterval = 0) {
        self.state = state
        self.on = on
        self.engine = engine
        self.mode = mode
        self.startedAt = startedAt
    }

    var diagLine: String {
        "mic on=\(on ? 1 : 0) engine=\(engine ? 1 : 0) state=\(state.rawValue) mode=\(mode.rawValue)"
    }

    var stateMessage: [String: Any] {
        ["type": "mic", "on": on, "engine": engine, "state": state.rawValue,
         "started": on ? startedAt : 0.0]
    }
}

struct MicTransition: Equatable {
    let snapshot: MicSnapshot
    let alert: String?
}

struct MicStateMachine {
    private(set) var snapshot: MicSnapshot

    init(mode: MicMode = .onDemand) {
        self.snapshot = MicSnapshot(state: .idle, on: false, engine: false, mode: mode)
    }

    mutating func setMode(_ mode: MicMode) {
        snapshot = MicSnapshot(state: snapshot.state, on: snapshot.on, engine: snapshot.engine, mode: mode, startedAt: snapshot.startedAt)
    }

    mutating func handle(_ event: MicEvent) -> MicTransition {
        var alert: String? = nil
        switch event {
        case .listen:
            if snapshot.state == .idle {
                snapshot = MicSnapshot(state: .arming, on: true, engine: false, mode: snapshot.mode,
                                       startedAt: Date().timeIntervalSince1970)
            }
        case .activated:
            if snapshot.state == .arming {
                snapshot = MicSnapshot(state: .live, on: true, engine: true, mode: snapshot.mode,
                                       startedAt: snapshot.startedAt)
            }
        case .activationFailed(let reason):
            if snapshot.state == .arming {
                snapshot = MicSnapshot(state: .idle, on: false, engine: false, mode: snapshot.mode, startedAt: 0)
                alert = reason
            }
        case .stop:
            if snapshot.state != .idle {
                snapshot = MicSnapshot(state: .stopping, on: false, engine: false, mode: snapshot.mode, startedAt: 0)
            }
        case .stopped:
            snapshot = MicSnapshot(state: .idle, on: false, engine: false, mode: snapshot.mode, startedAt: 0)
        case .engineFailed(let reason):
            if snapshot.state == .live || snapshot.state == .arming {
                snapshot = MicSnapshot(state: .idle, on: false, engine: false, mode: snapshot.mode, startedAt: 0)
                alert = reason
            }
        }
        return MicTransition(snapshot: snapshot, alert: alert)
    }
}

struct KeepAlivePolicy {
    static func micNeedsSession(engine: Bool, state: MicState) -> Bool {
        engine || state != .idle
    }

    static func shouldPlay(keepAliveEnabled: Bool, micState: MicState, micEngineRunning: Bool) -> Bool {
        keepAliveEnabled && !micNeedsSession(engine: micEngineRunning, state: micState)
    }

    static func shouldPlay(keepAliveEnabled: Bool, snapshot: MicSnapshot) -> Bool {
        shouldPlay(keepAliveEnabled: keepAliveEnabled,
                   micState: snapshot.state,
                   micEngineRunning: snapshot.engine)
    }

    static func shouldPlay(keepAliveEnabled: Bool, micEngineRunning: Bool) -> Bool {
        keepAliveEnabled && !micEngineRunning
    }
}

struct BGRefreshPolicy {
    static let workWindow: TimeInterval = 20
}

final class CompletionLatch {
    private let lock = NSLock()
    private var completed = false
    private(set) var completions = 0
    private(set) var result: Bool?

    @discardableResult
    func finish(success: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if completed { return false }
        completed = true
        completions += 1
        result = success
        return true
    }
}

struct ScheduleWindow {
    static func contains(hour: Int, start: Int, end: Int, enabled: Bool) -> Bool {
        guard enabled else { return true }
        let h = ((hour % 24) + 24) % 24
        let s = ((start % 24) + 24) % 24
        let e = ((end % 24) + 24) % 24
        if s == e { return true }
        if s < e { return h >= s && h < e }
        return h >= s || h < e
    }
}

enum DateTimeNow {
    static func hour(_ date: Date = Date(), calendar: Calendar = .current) -> Int {
        calendar.component(.hour, from: date)
    }
}
