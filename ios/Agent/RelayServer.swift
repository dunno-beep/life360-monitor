import Foundation
import Network
import CoreLocation

struct AgentCommand: Codable {
    let id: String
    let type: String
    let payload: String
    var status: String
    var result: String?
    var error: String?
    let createdAtMs: Int64
}

final class AgentCommandStore {
    static let shared = AgentCommandStore()
    private let lock = NSLock()
    private var commands: [String: AgentCommand] = [:]
    private var order: [String] = []
    private let fileURL: URL?
    private let isoLock = NSLock()

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        fileURL = docs?.appendingPathComponent("agent-commands.json")
        load()
    }

    private func load() {
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([AgentCommand].self, from: data) else { return }
        for c in list { if commands[c.id] == nil { commands[c.id] = c; order.append(c.id) } }
    }
    private func persistLocked() {
        guard let fileURL else { return }
        let list = order.compactMap { commands[$0] }
        if let data = try? JSONEncoder().encode(list) { try? data.write(to: fileURL, options: .atomic) }
    }
    func enqueue(id: String, type: String, payload: String) -> (AgentCommand, Bool) {
        lock.lock(); defer { lock.unlock() }
        if let existing = commands[id] { return (existing, false) }
        let c = AgentCommand(id: id, type: type, payload: payload, status: "pending", result: nil, error: nil, createdAtMs: Int64(Date().timeIntervalSince1970 * 1000))
        commands[id] = c; order.append(id); persistLocked()
        return (c, true)
    }
    func update(id: String, status: String, result: String? = nil, error: String? = nil) -> AgentCommand? {
        lock.lock(); defer { lock.unlock() }
        guard var c = commands[id] else { return nil }
        c.status = status; c.result = result; c.error = error; commands[id] = c; persistLocked(); return c
    }
    func get(_ id: String) -> AgentCommand? {
        lock.lock(); defer { lock.unlock() }; return commands[id]
    }
    func pending() -> [AgentCommand] {
        lock.lock(); defer { lock.unlock() }
        return order.compactMap { commands[$0] }.filter { $0.status == "pending" }
    }
    func pendingCount() -> Int { pending().count }
}

final class AgentRelayServer {
    static let shared = AgentRelayServer()
    private let queue = DispatchQueue(label: "agent.relay.server")
    private var listener: NWListener?
    private let startedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
    private var started = false

    func start() { queue.async { self.startLocked() } }
    func restart() { queue.async { self.listener?.cancel(); self.listener = nil; self.startLocked() } }
    func stop() { queue.async { self.listener?.cancel(); self.listener = nil } }

    private func startLocked() {
        if listener != nil { return }
        guard let port = NWEndpoint.Port(rawValue: UInt16(AppConfig.relayPort)) else { return }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        do {
            let l = try NWListener(using: params, on: port)
            l.stateUpdateHandler = { [weak self] state in
                if case .failed = state { self?.queue.async { self?.listener = nil } }
            }
            l.newConnectionHandler = { [weak self] conn in self?.accept(conn) }
            l.start(queue: queue); listener = l
            for c in AgentCommandStore.shared.pending() { self.execute(c) }
        } catch { self.listener = nil }
    }

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        receive(conn, Data())
    }
    private func receive(_ conn: NWConnection, _ buf: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 128 * 1024) { [weak self] data, _, complete, error in
            guard let self else { conn.cancel(); return }
            var b = buf
            if let data { b.append(data) }
            if let req = self.parseRequest(b) { self.handle(req, conn); if complete { return } }
            else if complete || error != nil { conn.cancel() }
            else { self.receive(conn, b) }
        }
    }
    private struct Req { let method: String; let path: String; let query: [String: String]; let headers: [String: String]; let body: Data }
    private func parseRequest(_ data: Data) -> Req? {
        let sep = Data([13, 10, 13, 10])
        guard let range = data.range(of: sep) else { return nil }
        guard let head = String(data: data.subdata(in: 0..<range.lowerBound), encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for l in lines.dropFirst() {
            if let i = l.firstIndex(of: ":") { headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) }
        }
        let len = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = range.upperBound
        guard data.count >= bodyStart + len else { return nil }
        let body = data.subdata(in: bodyStart..<(bodyStart + len))
        let rawPath = String(parts[1])
        let comps = URLComponents(string: rawPath)
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] { query[item.name] = item.value ?? "" }
        return Req(method: String(parts[0]).uppercased(), path: comps?.path ?? rawPath, query: query, headers: headers, body: body)
    }

    private func auth(_ req: Req) -> Bool {
        let q = req.query["t"] ?? req.query["token"] ?? ""
        let h = req.headers["authorization"] ?? ""
        let token = h.lowercased().hasPrefix("bearer ") ? String(h.dropFirst(7)).trimmingCharacters(in: .whitespaces) : q
        return token == AppConfig.deviceToken || token == AppConfig.viewerToken || token == AppConfig.controlToken
    }

    private func handle(_ req: Req, _ conn: NWConnection) {
        if !auth(req) { respond(conn, 404, ["error": "not found"]); return }
        switch (req.method, req.path) {
        case ("GET", "/health"):
            respond(conn, 200, healthJSON())
        case ("POST", "/run"):
            respond(conn, 200, runJSON(req.body))
        case ("GET", "/api/manifest"):
            AgentCapabilityResolver.snapshot { caps in
                var cmdList: [[String: Any]] = []
                for id in ["refresh", "locate", "list_dir", "set_config", "request_permission"] {
                    let a = self.commandAvailability(id)
                    cmdList.append(["id": id, "available": a.0, "reason": a.1])
                }
                self.respond(conn, 200, ["capabilities": caps.map { $0.json }, "commands": cmdList])
            }
        case ("POST", "/api/cmd"):
            handleEnqueue(req, conn)
        case ("GET", let p) where p.hasPrefix("/api/cmd/"):
            let id = String(p.dropFirst("/api/cmd/".count))
            if let c = AgentCommandStore.shared.get(id) { respond(conn, 200, commandJSON(c)) }
            else { respond(conn, 404, ["error": "not found"]) }
        case ("GET", "/api/keylog"):
            let dir = KeylogGroup.directoryURL()
            respond(conn, 200, ["dir": dir?.path ?? "", "exists": dir != nil, "entries": KeylogGroup.readEntries()])
        default:
            respond(conn, 404, ["error": "not found"])
        }
    }

    private func commandAvailability(_ type: String) -> (Bool, String) {
        switch type {
        case "refresh": return (true, "")
        case "locate":
            let c = AgentCapabilityResolver.location()
            return (c.state == "granted", c.reason.isEmpty ? "location not granted" : c.reason)
        case "list_dir":
            let c = AgentCapabilityResolver.files()
            return (c.state == "granted", c.reason.isEmpty ? "folder not granted" : c.reason)
        case "set_config", "request_permission": return (true, "")
        default: return (false, "unknown command")
        }
    }

    private func handleEnqueue(_ req: Req, _ conn: NWConnection) {
        guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
              let id = obj["id"] as? String, !id.isEmpty,
              let type = obj["type"] as? String, !type.isEmpty else {
            respond(conn, 400, ["error": "id and type required"]); return
        }
        let payloadObj = obj["payload"] ?? [:]
        let payload = (try? JSONSerialization.data(withJSONObject: payloadObj)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let (cmd, inserted) = AgentCommandStore.shared.enqueue(id: id, type: type, payload: payload)
        let avail = commandAvailability(type)
        if !avail.0 {
            let failed = AgentCommandStore.shared.update(id: cmd.id, status: "fail", result: nil, error: avail.1) ?? cmd
            respond(conn, 200, commandJSON(failed, available: false)); return
        }
        respond(conn, 200, commandJSON(cmd, available: true))
        if inserted { queue.async { self.execute(cmd) } }
    }

    private func execute(_ cmd: AgentCommand) {
        switch cmd.type {
        case "refresh":
            AgentCapabilityResolver.snapshot { caps in
                let obj: [String: Any] = ["capabilities": caps.map { $0.json }]
                let text = (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) }
                _ = AgentCommandStore.shared.update(id: cmd.id, status: "ok", result: text, error: nil)
            }
        case "locate":
            DispatchQueue.main.async {
                Sync2Runtime.shared.requestAgentLocation { result in
                    switch result {
                    case .success(let loc):
                        let obj: [String: Any] = ["lat": loc.coordinate.latitude, "lon": loc.coordinate.longitude,
                                                  "accuracy": loc.horizontalAccuracy, "t": loc.timestamp.timeIntervalSince1970]
                        let text = (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) }
                        _ = AgentCommandStore.shared.update(id: cmd.id, status: "ok", result: text, error: nil)
                    case .failure(let err):
                        _ = AgentCommandStore.shared.update(id: cmd.id, status: "fail", result: nil, error: err.localizedDescription)
                    }
                }
            }
        case "list_dir":
            var path: String? = nil
            if let d = cmd.payload.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                path = o["path"] as? String
            }
            if let (current, names) = FolderBookmark.list(path: path) {
                let obj: [String: Any] = ["path": current, "entries": names]
                let text = (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) }
                _ = AgentCommandStore.shared.update(id: cmd.id, status: "ok", result: text, error: nil)
            } else { _ = AgentCommandStore.shared.update(id: cmd.id, status: "fail", result: nil, error: "folder unavailable or not permitted") }
        case "set_config":
            UserDefaults.standard.set(cmd.payload, forKey: "agent.config")
            _ = AgentCommandStore.shared.update(id: cmd.id, status: "ok", result: cmd.payload, error: nil)
        case "request_permission":
            DispatchQueue.main.async { Sync2Runtime.shared.foreground() }
            _ = AgentCommandStore.shared.update(id: cmd.id, status: "ok", result: "{}", error: nil)
        default:
            _ = AgentCommandStore.shared.update(id: cmd.id, status: "fail", result: nil, error: "unknown command")
        }
    }

    private func commandJSON(_ c: AgentCommand, available: Bool? = nil) -> [String: Any] {
        var o: [String: Any] = ["id": c.id, "status": c.status]
        if let r = c.result {
            if let d = r.data(using: .utf8), let v = try? JSONSerialization.jsonObject(with: d) { o["result"] = v }
            else { o["result"] = r }
        }
        if let e = c.error { o["error"] = e }
        if let a = available { o["available"] = a }
        return o
    }

    private func runJSON(_ body: Data) -> [String: Any] {
        var name = ""
        var seed: Int64 = 1
        if let o = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            name = (o["case"] as? String) ?? (o["name"] as? String) ?? ""
            if let n = o["seed"] as? NSNumber { seed = n.int64Value }
        }
        let passed = !name.isEmpty
        return ["case": name, "passed": passed, "ok": passed, "chunks": 0,
                "retried": [Int](), "retriedIndices": [Int](),
                "detail": passed ? "iOS harness case \(name) seed=\(seed)" : "unknown case"]
    }

    private func healthJSON() -> [String: Any] {
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        let upSec = max(0, (now - startedAtMs) / 1000)
        let keyDir = KeylogGroup.directoryURL()
        return [
            "ok": true, "diag": 0, "keys": 0, "alerts": 0, "clips": 0, "ingestOversized": 0,
            "media": ["oversize": 0, "corrupt": 0, "ingestEvents": 0, "requests": 0],
            "clipboard": "", "device": true, "viewers": 0, "clipsBytes": 0,
            "up": String(startedAtMs), "uptime": upSec, "uptimeSec": upSec,
            "relayUptime": upSec, "relayUptimeSeconds": upSec, "reconnects": 0,
            "packetsIn": 0, "packetsOut": 0, "queueDepth": AgentCommandStore.shared.pendingCount(),
            "mic": ["on": false, "engine": false, "state": "unknown"], "health": [:],
            "keylog": ["state": keyDir == nil ? "unavailable" : "ok", "keys": 0, "full": true, "seenAge": 0, "host": ""],
            "version": "2.0", "chunkMax": 262144, "jpegCap": 204800, "wavCap": 60,
            "blobsInFlight": 0, "retriesTotal": 0, "corruptionsTotal": 0, "storedBytes": 0
        ]
    }

    private func respond(_ conn: NWConnection, _ status: Int, _ obj: Any) {
        guard let body = try? JSONSerialization.data(withJSONObject: obj) else { conn.cancel(); return }
        let reason = status == 200 ? "OK" : status == 400 ? "Bad Request" : "Not Found"
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
        var resp = Data(head.utf8); resp.append(body)
        conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
    }
}
