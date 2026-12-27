import Foundation

protocol Transport: AnyObject {
    var isUp: Bool { get }
    var onReceive: ((Data) -> Void)? { get set }
    func send(_ data: Data)
}

protocol ManagedTransport: Transport {
    var onStateChange: ((Bool) -> Void)? { get set }
    func connect()
    func disconnect()
}

struct ReconnectPolicy: Equatable {
    let base: TimeInterval
    let cap: TimeInterval
    let maxAttempts: Int

    init(base: TimeInterval = 3, cap: TimeInterval = 60, maxAttempts: Int = 8) {
        self.base = base
        self.cap = cap
        self.maxAttempts = maxAttempts
    }

    func delay(forAttempt attempt: Int) -> TimeInterval? {
        guard attempt >= 1, attempt <= maxAttempts else { return nil }
        var d = base
        var i = 1
        while i < attempt && d < cap {
            d = min(cap, d * 2)
            i += 1
        }
        return min(cap, d)
    }

    /// Backoff with bounded jitter, always capped at `cap` (60s default).
    func jitteredDelay(forAttempt attempt: Int, jitterFraction: Double = 0.2,
                       random: (ClosedRange<Double>) -> Double = { Double.random(in: $0) }) -> TimeInterval? {
        guard let baseDelay = delay(forAttempt: attempt) else { return nil }
        let f = max(0, min(0.9, jitterFraction))
        let factor = 1.0 + random(-f...f)
        return max(0.1, min(cap, baseDelay * factor))
    }
}

enum TransportKind: String {
    case none
    case webSocket
    case mqtt
}
