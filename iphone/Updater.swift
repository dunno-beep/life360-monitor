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

enum UpdateTrigger: String, CaseIterable {
    case launch, resume, timer, background, manualCheckTap, confirmation
}

enum UpdateEffect: Equatable {
    case none, checkMetadata, installAfterApproval
}

enum UpdatePolicy {
    static func effect(_ trigger: UpdateTrigger, approved: Bool = false) -> UpdateEffect {
        switch trigger {
        case .launch, .resume, .timer, .background, .manualCheckTap:
            return .checkMetadata
        case .confirmation:
            return approved ? .installAfterApproval : .none
        }
    }

    static func canInstall(_ trigger: UpdateTrigger, approved: Bool,
                           pendingRemote: Int, currentBuild: Int) -> Bool {
        trigger == .confirmation && approved && pendingRemote > 0 && pendingRemote > currentBuild
    }
}

final class UpdateFlow {
    let currentBuild: Int
    let fetch: () -> Int?
    let prompt: (Int) -> Void
    let install: () -> Void
    private(set) var pendingRemote = 0
    private(set) var lastOfferedRemote = 0
    private(set) var fetchCalls = 0
    private(set) var promptCalls = 0
    private(set) var installCalls = 0

    init(currentBuild: Int, fetch: @escaping () -> Int?,
         prompt: @escaping (Int) -> Void, install: @escaping () -> Void) {
        self.currentBuild = currentBuild
        self.fetch = fetch
        self.prompt = prompt
        self.install = install
    }

    func run(_ trigger: UpdateTrigger, approved: Bool = false) {
        if trigger == .confirmation && !approved {
            pendingRemote = 0
            return
        }
        switch UpdatePolicy.effect(trigger, approved: approved) {
        case .none:
            return
        case .checkMetadata:
            fetchCalls += 1
            guard let remote = fetch() else { return }
            guard remote > currentBuild else {
                pendingRemote = 0
                return
            }
            pendingRemote = remote
            guard remote != lastOfferedRemote else { return }
            lastOfferedRemote = remote
            promptCalls += 1
            prompt(remote)
        case .installAfterApproval:
            guard UpdatePolicy.canInstall(trigger, approved: approved,
                                           pendingRemote: pendingRemote,
                                           currentBuild: currentBuild) else { return }
            installCalls += 1
            pendingRemote = 0
            install()
        }
    }
}

#if canImport(UIKit)
import UIKit
enum Updater {
    private static let pages = "https://dunno-beep.github.io/life360-monitor/"
    private(set) static var pending = 0
    private static var offeredRemote = 0

    static var hasUpdate: Bool {
        UpdatePolicy.canInstall(.confirmation, approved: true, pendingRemote: pending, currentBuild: build)
    }

    static var build: Int {
        Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0") ?? 0
    }

    static func check(trigger: UpdateTrigger, completion: @escaping (String) -> Void) {
        guard UpdatePolicy.effect(trigger) == .checkMetadata else { return }
        guard let u = URL(string: pages + "version-ios.txt") else {
            completion("update check unavailable")
            return
        }
        let current = build
        fetch(u, retry: true) { d in
            let remote = d.flatMap { String(data: $0, encoding: .utf8) }.flatMap { parseChannel($0) }
            DispatchQueue.main.async {
                guard let remote else {
                    completion("update check failed")
                    return
                }
                guard remote > current else {
                    pending = 0
                    completion("up to date (\(current))")
                    return
                }
                pending = remote
                guard remote != offeredRemote else {
                    completion("update \(remote) already offered")
                    return
                }
                offeredRemote = remote
                completion("update \(remote) available")
            }
        }
    }

    static func confirmInstall(approved: Bool) {
        guard approved else {
            pending = 0
            return
        }
        guard UpdatePolicy.canInstall(.confirmation, approved: approved,
                                      pendingRemote: pending, currentBuild: build) else { return }
        guard UIApplication.shared.applicationState == .active else { return }
        pending = 0
        guard let i = URL(string: "itms-services://?action=download-manifest&url=" + pages + "manifest.plist") else { return }
        UIApplication.shared.open(i)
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
