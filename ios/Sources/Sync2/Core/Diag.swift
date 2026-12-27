import Foundation

final class DiagHTTPClient {
    let baseURL: URL
    let token: String
    let session: URLSession
    var timeout: TimeInterval = 4

    init(baseURL: URL, token: String, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
    }

    func post(line: String, completion: ((Bool) -> Void)? = nil) {
        guard let url = URL(string: baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/diag") else {
            completion?(false); return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        guard let body = try? JSONSerialization.data(withJSONObject: ["line": String(line.prefix(800))]) else {
            completion?(false); return
        }
        req.httpBody = body
        session.dataTask(with: req) { _, resp, err in
            let ok = err == nil && (resp as? HTTPURLResponse)?.statusCode == 200
            completion?(ok)
        }.resume()
    }
}

final class Diag {
    static let shared = Diag()

    let cap: Int
    var client: DiagHTTPClient?
    private let lock = NSLock()
    private var ring: [String] = []

    init(client: DiagHTTPClient? = nil, cap: Int = 500) {
        self.client = client
        self.cap = max(1, cap)
    }

    func log(_ line: String) {
        let entry = "\(Int(Date().timeIntervalSince1970)) \(line)"
        lock.lock()
        ring.append(entry)
        if ring.count > cap { ring.removeFirst(ring.count - cap) }
        let c = client
        lock.unlock()
        c?.post(line: entry)
    }

    func snapshot() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return ring
    }

    func clear() {
        lock.lock(); ring.removeAll(); lock.unlock()
    }
}
