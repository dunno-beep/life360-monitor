import Foundation

final class AppGroupStore {
    static let shared = AppGroupStore(suiteName: AppConfig.appGroup)
    private let defaults: UserDefaults?
    let suiteName: String

    init(suiteName: String = AppConfig.appGroup) {
        self.suiteName = suiteName
        self.defaults = UserDefaults(suiteName: suiteName)
    }

    func write(_ key: String, _ value: Any) {
        defaults?.set(value, forKey: key)
    }

    func readString(_ key: String) -> String? {
        defaults?.string(forKey: key)
    }

    func readDouble(_ key: String) -> Double? {
        guard defaults?.object(forKey: key) != nil else { return nil }
        return defaults?.double(forKey: key)
    }

    func removeAll() {
        for key in defaults?.dictionaryRepresentation().keys ?? Dictionary<String, Any>().keys {
            if key.hasPrefix("sync2.") { defaults?.removeObject(forKey: key) }
        }
    }
}

struct ClipboardTracker {
    let maxChars: Int
    private(set) var last: String?

    init(maxChars: Int = 2000) {
        self.maxChars = max(1, maxChars)
    }

    mutating func consider(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        let clipped = String(text.prefix(maxChars))
        if clipped == last { return nil }
        last = clipped
        return clipped
    }

    mutating func reset() { last = nil }
}

struct PairingPayload: Equatable {
    var relay: String
    var port: Int
    var device: String
    var viewer: String
    var group: String
}

enum PairingCode {
    static let scheme = "sync2"
    static let host = "pair"
    static let version = "1"

    static func encode(_ p: PairingPayload) -> String? {
        guard !p.relay.isEmpty, p.port > 0, p.port <= 65535,
              !p.device.isEmpty, !p.viewer.isEmpty, !p.group.isEmpty else { return nil }
        var comps = URLComponents()
        comps.scheme = scheme
        comps.host = host
        comps.queryItems = [
            URLQueryItem(name: "v", value: version),
            URLQueryItem(name: "relay", value: p.relay),
            URLQueryItem(name: "port", value: String(p.port)),
            URLQueryItem(name: "device", value: p.device),
            URLQueryItem(name: "viewer", value: p.viewer),
            URLQueryItem(name: "group", value: p.group)
        ]
        return comps.string
    }

    static func decode(_ raw: String) -> PairingPayload? {
        guard let comps = URLComponents(string: raw),
              comps.scheme == scheme, comps.host == host,
              let items = comps.queryItems else { return nil }
        var map: [String: String] = [:]
        for item in items {
            if let value = item.value { map[item.name] = value }
        }
        guard map["v"] == version,
              let relay = map["relay"], !relay.isEmpty,
              let portText = map["port"], let port = Int(portText), port > 0, port <= 65535,
              let device = map["device"], !device.isEmpty,
              let viewer = map["viewer"], !viewer.isEmpty,
              let group = map["group"], !group.isEmpty else { return nil }
        return PairingPayload(relay: relay, port: port, device: device, viewer: viewer, group: group)
    }

    static func current(relay: String) -> PairingPayload {
        PairingPayload(relay: relay, port: AppConfig.relayPort, device: AppConfig.deviceToken,
                       viewer: AppConfig.viewerToken, group: AppConfig.appGroup)
    }
}
