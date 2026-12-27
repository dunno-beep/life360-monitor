import Foundation

final class RelayWatchdog {
    private let baseURL: URL
    private let token: String
    private var timer: Timer?
    private var fails = 0
    private var onAlert: ((String, String, Bool) -> Void)?

    init(baseURL: URL, token: String = AppConfig.viewerToken) {
        self.baseURL = baseURL
        self.token = token
    }

    func start(onAlert: ((String, String, Bool) -> Void)? = nil) {
        self.onAlert = onAlert
        timer?.invalidate()
        let interval = LowPowerPolicy.adjusted(interval: RelayWatchdogState.interval,
                                               lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in self?.check() }
        check()
    }

    func stop() {
        timer?.invalidate(); timer = nil
        fails = 0
    }

    func check() {
        guard let url = URL(string: baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/health") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 4
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: req) { [weak self] _, resp, err in
            let ok = err == nil && (resp as? HTTPURLResponse)?.statusCode == 200
            DispatchQueue.main.async {
                guard let self else { return }
                if ok {
                    self.fails = 0
                    return
                }
                self.fails += 1
                Diag.shared.log("relay watchdog fail count=\(self.fails) target=\(url.host ?? "")")
                if self.fails >= RelayWatchdogState.failureAlertAfter {
                    self.onAlert?("Relay unavailable", "health check failed", false)
                }
            }
        }.resume()
    }
}
