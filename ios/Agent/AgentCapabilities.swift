import Foundation
import UserNotifications
import CoreLocation
import HealthKit

struct AgentCapability {
    let id: String
    let state: String // granted | denied | unavailable
    let reason: String
    let checkedAtMs: Int64

    var json: [String: Any] {
        ["id": id, "state": state, "reason": reason, "checkedAt": checkedAtMs]
    }
}

enum AgentCapabilityResolver {
    static func locationStatus() -> CLAuthorizationStatus {
        if Thread.isMainThread { return CLLocationManager().authorizationStatus }
        var status: CLAuthorizationStatus = .notDetermined
        DispatchQueue.main.sync { status = CLLocationManager().authorizationStatus }
        return status
    }

    static func hasHealthEntitlement() -> Bool {
        // SecTask APIs are unavailable on iOS. Read the embedded provisioning
        // profile that automatic signing puts in the app bundle and verify the
        // HealthKit entitlement is present and true.
        let profile = Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")
        guard let data = try? Data(contentsOf: profile) else { return false }
        let key = Data("<key>com.apple.developer.healthkit</key>".utf8)
        guard let range = data.range(of: key) else { return false }
        let tail = data[range.upperBound..<min(data.count, range.upperBound + 64)]
        guard let text = String(data: tail, encoding: .isoLatin1) else { return false }
        let compact = text.filter { !$0.isWhitespace }
        return compact.hasPrefix("<true/>") || compact.hasPrefix("<true></true>")
    }

    static func notifications(completion: @escaping (AgentCapability) -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let state: String
            let reason: String
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                state = "granted"; reason = ""
            case .denied:
                state = "denied"; reason = "notification permission denied"
            case .notDetermined:
                state = "denied"; reason = "notification permission not determined"
            @unknown default:
                state = "unavailable"; reason = "unknown notification authorization"
            }
            completion(AgentCapability(id: "notifications", state: state, reason: reason,
                                       checkedAtMs: Int64(Date().timeIntervalSince1970 * 1000)))
        }
    }

    static func location() -> AgentCapability {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        if !CLLocationManager.locationServicesEnabled() {
            return AgentCapability(id: "location", state: "unavailable", reason: "location services disabled", checkedAtMs: now)
        }
        switch locationStatus() {
        case .authorizedAlways, .authorizedWhenInUse:
            return AgentCapability(id: "location", state: "granted", reason: "", checkedAtMs: now)
        case .denied:
            return AgentCapability(id: "location", state: "denied", reason: "location permission denied", checkedAtMs: now)
        case .restricted:
            return AgentCapability(id: "location", state: "unavailable", reason: "location restricted", checkedAtMs: now)
        case .notDetermined:
            return AgentCapability(id: "location", state: "denied", reason: "location permission not determined", checkedAtMs: now)
        @unknown default:
            return AgentCapability(id: "location", state: "unavailable", reason: "unknown location state", checkedAtMs: now)
        }
    }

    static func health() -> AgentCapability {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        guard hasHealthEntitlement() else {
            return AgentCapability(id: "health", state: "unavailable", reason: "no entitlement", checkedAtMs: now)
        }
        guard HKHealthStore.isHealthDataAvailable() else {
            return AgentCapability(id: "health", state: "unavailable", reason: "HealthKit unavailable", checkedAtMs: now)
        }
        let store = HKHealthStore()
        guard let type = HKQuantityType.quantityType(forIdentifier: .stepCount) else {
            return AgentCapability(id: "health", state: "unavailable", reason: "health type unavailable", checkedAtMs: now)
        }
        let s: String
        let r: String
        switch store.authorizationStatus(for: type) {
        case .sharingAuthorized:
            s = "granted"; r = ""
        case .sharingDenied:
            s = "denied"; r = "health access denied"
        case .notDetermined:
            s = "denied"; r = "health access not determined"
        @unknown default:
            s = "unavailable"; r = "unknown health authorization"
        }
        return AgentCapability(id: "health", state: s, reason: r, checkedAtMs: now)
    }

    static func files() -> AgentCapability {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        guard FolderBookmark.hasBookmark() else {
            return AgentCapability(id: "files", state: "denied", reason: "no folder selected", checkedAtMs: now)
        }
        if let url = FolderBookmark.resolve() {
            return AgentCapability(id: "files", state: "granted", reason: url.lastPathComponent, checkedAtMs: now)
        }
        return AgentCapability(id: "files", state: "denied", reason: "bookmark resolution failed", checkedAtMs: now)
    }

    static func keylog() -> AgentCapability {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        if let dir = KeylogGroup.directoryURL() {
            return AgentCapability(id: "keylog", state: "granted", reason: dir.path, checkedAtMs: now)
        }
        return AgentCapability(id: "keylog", state: "unavailable", reason: "app group container unavailable", checkedAtMs: now)
    }

    static func snapshot(completion: @escaping ([AgentCapability]) -> Void) {
        notifications { notif in
            let rest = [location(), health(), files(), keylog()]
            completion([notif] + rest)
        }
    }
}

enum FolderBookmark {
    static let key = "agent.folder.bookmark"
    static func hasBookmark() -> Bool {
        UserDefaults.standard.data(forKey: key) != nil
    }
    static func save(_ url: URL) -> Bool {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(data, forKey: key)
            return true
        } catch { return false }
    }
    static func resolve() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    static func list(path: String?) -> (String, [String])? {
        guard let root = resolve() else { return nil }
        let access = root.startAccessingSecurityScopedResource()
        defer { if access { root.stopAccessingSecurityScopedResource() } }
        let target: URL
        if let path, !path.isEmpty {
            let cleaned = URL(fileURLWithPath: path).standardizedFileURL
            guard cleaned.path.hasPrefix(root.standardizedFileURL.path) else { return nil }
            target = cleaned
        } else {
            target = root
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: target.path) else { return nil }
        return (target.path, names.sorted())
    }
    static func clear() { UserDefaults.standard.removeObject(forKey: key) }
}

enum KeylogGroup {
    static func directoryURL() -> URL? {
        guard let base = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AppConfig.appGroup) else { return nil }
        let dir = base.appendingPathComponent("keylog", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return FileManager.default.fileExists(atPath: dir.path) ? dir : nil
    }
    static func readEntries(limit: Int = 500) -> [Any] {
        guard let dir = directoryURL() else { return [] }
        var files: [URL] = []
        if let e = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            files = e.filter { $0.pathExtension == "jsonl" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
        }
        var entries: [Any] = []
        for f in files {
            guard let text = try? String(contentsOf: f, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n").suffix(limit) {
                if let d = line.data(using: .utf8),
                   let o = try? JSONSerialization.jsonObject(with: d) {
                    entries.append(o)
                    if entries.count >= limit { return entries }
                } else {
                    entries.append(String(line))
                }
            }
        }
        return entries
    }
}
