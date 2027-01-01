import Foundation
#if canImport(UIKit)
import UIKit
#endif

final class Updater {
    static let shared = Updater()

    static let versionURL = URL(string: "https://github.com/dunno-beep/life360-monitor/releases/download/latest/ios-version.txt")!
    static let manifestURLString = "https://github.com/dunno-beep/life360-monitor/releases/download/latest/manifest.plist"
    static let lastPromptedKeyDefault = "sync2.updater.lastPromptedBuild"

    typealias Fetcher = (@escaping (Result<String, Error>) -> Void) -> Void

    private let fetcher: Fetcher
    private let opener: (URL) -> Void
    private let defaults: UserDefaults
    private let lastPromptedKey: String
    private let currentBuildProvider: () -> Int
    private let activeProvider: () -> Bool
    private let logger: (String) -> Void
    private let lock = NSLock()
    private var checkedThisForeground = false
    private var inFlight = false

    init(fetcher: @escaping Fetcher = Updater.defaultFetch,
         opener: @escaping (URL) -> Void = Updater.defaultOpen,
         defaults: UserDefaults = .standard,
         lastPromptedKey: String = Updater.lastPromptedKeyDefault,
         currentBuild: @escaping () -> Int = Updater.bundleBuildNumber,
         isActive: @escaping () -> Bool = Updater.defaultIsActive,
         logger: @escaping (String) -> Void = { Diag.shared.log($0) }) {
        self.fetcher = fetcher
        self.opener = opener
        self.defaults = defaults
        self.lastPromptedKey = lastPromptedKey
        self.currentBuildProvider = currentBuild
        self.activeProvider = isActive
        self.logger = logger
    }

    static func bundleBuildNumber() -> Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0") ?? 0
    }

    static func parseVersion(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return Int(trimmed)
    }

    static var installURL: URL? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        guard let encoded = manifestURLString.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "itms-services://?action=download-manifest&url=\(encoded)")
    }

    func checkForUpdate() {
        guard activeProvider() else { return }
        lock.lock()
        if checkedThisForeground || inFlight {
            lock.unlock()
            return
        }
        checkedThisForeground = true
        inFlight = true
        lock.unlock()

        fetcher { [weak self] result in
            guard let self else { return }
            defer {
                self.lock.lock()
                self.inFlight = false
                self.lock.unlock()
            }
            switch result {
            case .failure(let error):
                self.logger("update check failed: \(error.localizedDescription)")
            case .success(let text):
                guard let remote = Self.parseVersion(text) else {
                    self.logger("update check failed: invalid ios-version.txt")
                    return
                }
                guard self.activeProvider() else { return }
                let current = self.currentBuildProvider()
                let lastPrompted = self.defaults.integer(forKey: self.lastPromptedKey)
                guard remote > current, remote != lastPrompted else { return }
                self.defaults.set(remote, forKey: self.lastPromptedKey)
                guard let url = Self.installURL else {
                    self.logger("update check failed: invalid install url")
                    return
                }
                self.opener(url)
            }
        }
    }

    func resetForeground() {
        lock.lock()
        checkedThisForeground = false
        lock.unlock()
    }

    private static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 5
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    static func defaultFetch(_ completion: @escaping (Result<String, Error>) -> Void) {
        var req = URLRequest(url: versionURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 5)
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        defaultSession.dataTask(with: req) { data, response, error in
            let result: Result<String, Error>
            if let error {
                result = .failure(error)
            } else if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                result = .failure(NSError(domain: "Updater", code: http.statusCode,
                                          userInfo: [NSLocalizedDescriptionKey: "version http \(http.statusCode)"]))
            } else if let data, let text = String(data: data, encoding: .utf8) {
                result = .success(text)
            } else {
                result = .failure(NSError(domain: "Updater", code: -1,
                                          userInfo: [NSLocalizedDescriptionKey: "invalid version response"]))
            }
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    static func defaultOpen(_ url: URL) {
#if canImport(UIKit)
        if Thread.isMainThread {
            UIApplication.shared.open(url)
        } else {
            DispatchQueue.main.async { UIApplication.shared.open(url) }
        }
#else
        _ = url
#endif
    }

    static func defaultIsActive() -> Bool {
#if canImport(UIKit)
        if Thread.isMainThread { return UIApplication.shared.applicationState == .active }
        var active = false
        DispatchQueue.main.sync { active = UIApplication.shared.applicationState == .active }
        return active
#else
        return true
#endif
    }
}
