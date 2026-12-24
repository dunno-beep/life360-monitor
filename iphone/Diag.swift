import Foundation

enum Diag {
    private static let q = DispatchQueue(label: "diag", qos: .utility)
    private static let lock = NSLock()
    private static var pending = [String]()
    private static var ring = [String]()
    private static var draining = false

    static func log(_ s: String) {
        NSLog("diag: %@", s)
        lock.lock()
        if pending.count >= 50 { pending.removeFirst() }
        let line = "\(Int(Date().timeIntervalSince1970)) \(s)"
        pending.append(line)
        ring.append(line)
        if ring.count > 500 { ring.removeFirst(ring.count - 500) }
        lock.unlock()
        drain()
    }

    static func snapshot() -> String {
        lock.lock(); defer { lock.unlock() }
        return ring.joined(separator: "\n")
    }

    static func dumpRecent() {
        lock.lock()
        let lines = Array(ring.suffix(100))
        lock.unlock()
        q.async {
            for line in lines { post(line) }
        }
    }

    private static func drain() {
        lock.lock()
        if draining || pending.isEmpty { lock.unlock(); return }
        draining = true
        let batch = pending; pending.removeAll()
        lock.unlock()
        q.async {
            for line in batch { post(line) }
            lock.lock(); draining = false; let more = !pending.isEmpty; lock.unlock()
            if more { drain() }
        }
    }

    private static func post(_ line: String) {
        guard let u = URL(string: "http://\(Config.host):\(Config.relayPort)/diag?token=\(Config.token)") else { return }
        var r = URLRequest(url: u)
        r.httpMethod = "POST"
        r.timeoutInterval = 3
        r.setValue("Bearer \(Config.token)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try? JSONSerialization.data(withJSONObject: ["line": line])
        URLSession.shared.dataTask(with: r).resume()
    }
}


enum AudioStateTrace {
    static func log(_ event: String, _ detail: String = "") {
        let thread = Thread.isMainThread ? "main" : "bg"
        let line = AudioTraceCore.line(event: event, detail: detail,
                                       at: Date().timeIntervalSince1970, thread: thread)
        Diag.log(line)
        NSLog("AudioState %@", line)
    }
}
