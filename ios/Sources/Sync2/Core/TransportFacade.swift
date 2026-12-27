import Foundation

final class TransportFacade: ManagedTransport {
    let webSocket: ManagedTransport
    let mqtt: ManagedTransport
    var onReceive: ((Data) -> Void)?
    var onStateChange: ((Bool) -> Void)?

    private let q = DispatchQueue(label: "sync2.transport.facade")
    private let stateLock = NSLock()
    private var _active: TransportKind = .none
    var active: TransportKind {
        stateLock.lock(); defer { stateLock.unlock() }
        return _active
    }
    private var preferred: TransportKind = .none
    private var started = false

    private func setActive(_ kind: TransportKind) {
        stateLock.lock(); _active = kind; stateLock.unlock()
    }

    var isUp: Bool {
        switch active {
        case .webSocket: return webSocket.isUp
        case .mqtt: return mqtt.isUp
        case .none: return false
        }
    }

    init(webSocket: ManagedTransport, mqtt: ManagedTransport) {
        self.webSocket = webSocket
        self.mqtt = mqtt
    }

    static func live(webSocketURL: URL, mqttURL: URL, token: String) -> TransportFacade {
        let ws = WebSocketTransport(url: webSocketURL, bearer: token)
        let mq = MQTTTransport(url: mqttURL, token: token)
        return TransportFacade(webSocket: ws, mqtt: mq)
    }

    func connect() {
        q.async {
            guard !self.started else { return }
            self.started = true
            self.startWebSocket()
        }
    }

    func disconnect() {
        q.async {
            self.started = false
            self.setActive(.none)
            self.preferred = .none
            self.webSocket.onReceive = nil
            self.webSocket.onStateChange = nil
            self.mqtt.onReceive = nil
            self.mqtt.onStateChange = nil
            self.webSocket.disconnect()
            self.mqtt.disconnect()
            self.onStateChange?(false)
        }
    }

    func stop() { disconnect() }

    func send(_ data: Data) {
        switch active {
        case .webSocket: webSocket.send(data)
        case .mqtt: mqtt.send(data)
        case .none: break
        }
    }

    private func startWebSocket() {
        preferred = .webSocket
        setActive(.none)
        mqtt.onReceive = nil
        mqtt.onStateChange = nil
        mqtt.disconnect()
        webSocket.onReceive = { [weak self] data in self?.onReceive?(data) }
        webSocket.onStateChange = { [weak self] up in
            guard let self else { return }
            self.q.async {
                guard self.started, self.preferred == .webSocket else { return }
                if up {
                    self.setActive(.webSocket)
                    self.onStateChange?(true)
                } else if self.active == .webSocket || self.active == .none {
                    self.fallbackToMQTT()
                }
            }
        }
        webSocket.connect()
    }

    private func fallbackToMQTT() {
        guard started else { return }
        webSocket.onReceive = nil
        webSocket.onStateChange = nil
        webSocket.disconnect()
        setActive(.none)
        preferred = .mqtt
        mqtt.onReceive = { [weak self] data in self?.onReceive?(data) }
        mqtt.onStateChange = { [weak self] up in
            guard let self else { return }
            self.q.async {
                guard self.started, self.preferred == .mqtt else { return }
                if up {
                    self.setActive(.mqtt)
                    self.onStateChange?(true)
                } else if self.active == .mqtt {
                    self.setActive(.none)
                    self.onStateChange?(false)
                }
            }
        }
        mqtt.connect()
    }
}

enum WebSocketTransportFactory {
    static func lazy() -> ManagedTransport {
        let host = EndpointPolicy.resolve(EndpointPolicy.currentNode()) ?? AppConfig.defaultTailnetHost
        return WebSocketTransport(url: URL(string: "ws://\(host):\(AppConfig.relayPort)\(AppConfig.wsPath)")!,
                                  bearer: AppConfig.deviceToken)
    }
}
