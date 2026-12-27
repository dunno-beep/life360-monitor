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
}

enum TransportKind: String {
    case none
    case webSocket
    case mqtt
}
