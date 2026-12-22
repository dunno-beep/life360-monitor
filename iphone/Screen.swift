import ReplayKit
import Vision
import CoreImage
import UIKit
import Foundation
import CryptoKit

@objc(Screen)
final class Screen: RPBroadcastSampleHandler, URLSessionWebSocketDelegate {
    private var task: URLSessionWebSocketTask?
    private var ready = false
    private var running = false
    private var connecting = false
    private var sentConnect = false
    private lazy var session: URLSession = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    private var last = Date(timeIntervalSince1970: 0)
    private var lastSig = -1
    private var recent: [String] = []
    private let ctx = CIContext()

    private var dev: String { UserDefaults.standard.string(forKey: "l360.devid") ?? "dev" }

    override func broadcastStarted(withSetupInfo info: [String: NSObject]?) {
        running = true
        connect()
    }

    override func broadcastFinished() {
        running = false
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        ready = false
        connecting = false
        sentConnect = false
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocolName: String?) {
        guard task === webSocketTask else { return }
        sendConnect(webSocketTask)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        guard task === webSocketTask else { return }
        dropped()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let ws = task as? URLSessionWebSocketTask, ws === self.task else { return }
        dropped()
    }

    private func dropped() {
        ready = false
        connecting = false
        sentConnect = false
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        guard running else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.running, self.task == nil else { return }
            self.connect()
        }
    }

    private func sendConnect(_ t: URLSessionWebSocketTask) {
        guard task === t, !sentConnect else { return }
        sentConnect = true
        t.send(.data(connectPacket())) { [weak self] err in
            guard let self, err != nil else { return }
            DispatchQueue.main.async { guard self.task === t else { return }; self.dropped() }
        }
    }

    private func connect() {
        guard running, !connecting, task == nil else { return }
        connecting = true
        sentConnect = false
        var c = URLComponents()
        c.scheme = "ws"
        c.host = Config.host
        c.port = Config.relayPort
        c.path = "/mqtt"
        c.queryItems = [URLQueryItem(name: "t", value: Config.viewer)]
        guard let u = c.url else { connecting = false; return }
        let t = session.webSocketTask(with: u, protocols: ["mqtt"])
        task = t
        t.resume()
        listen(t)
    }

    private func listen(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] res in
            guard let self = self else { return }
            guard self.task === t else { return }
            switch res {
            case .success(let msg):
                if case .data(let d) = msg, d.count > 3, d[0] >> 4 == 2, d[3] == 0 { self.ready = true }
                if case .string(let s) = msg, let d = s.data(using: .isoLatin1), d.count > 3, d[0] >> 4 == 2, d[3] == 0 { self.ready = true }
                self.listen(t)
            case .failure:
                self.dropped()
            }
        }
    }

    override func processSampleBuffer(_ sb: CMSampleBuffer, with type: RPSampleBufferType) {
        guard type == .video, ready, (UserDefaults.standard.object(forKey: "f_ocr") as? Bool) ?? true else { return }
        guard Date().timeIntervalSince(last) > 2.5 else { return }
        last = Date()
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let ci = CIImage(cvPixelBuffer: pb).transformed(by: CGAffineTransform(scaleX: 0.12, y: 0.12))
        guard let cg = ctx.createCGImage(ci, from: ci.extent) else { return }
        guard changed(cg) else { return }
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: cg, options: [:]).perform([req])
        let lines = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            .filter { $0.count > 2 && !recent.contains($0) }
        guard !lines.isEmpty else { return }
        recent.append(contentsOf: lines)
        if recent.count > 60 { recent.removeFirst(recent.count - 60) }
        publish(lines)
    }

    private func changed(_ cg: CGImage) -> Bool {
        guard let d = cg.dataProvider?.data as Data? else { return true }
        var sig = 0
        for i in stride(from: 0, to: min(d.count, 4096), by: 7) { sig = (sig &* 31 &+ Int(d[i])) & 0xFFFF }
        if sig == lastSig { return false }
        lastSig = sig
        return true
    }

    private func publish(_ lines: [String]) {
        guard ready, let t = task else { return }
        let body: [String: Any] = ["type": "ocr", "lines": lines, "dev": dev,
                                   "t": Date().timeIntervalSince1970]
        guard let d = try? JSONSerialization.data(withJSONObject: body),
              let s = String(data: d, encoding: .utf8),
              let sealed = Crypto.seal(s, dir: 2) else { return }
        t.send(.data(pubPacket(topic: Config.upTopic, payload: Data(sealed.utf8)))) { _ in }
    }

    private func str(_ s: String) -> Data {
        let b = Data(s.utf8)
        var d = Data([UInt8(b.count >> 8), UInt8(b.count & 0xFF)])
        d.append(b)
        return d
    }
    private func rl(_ n: Int) -> Data {
        var x = n
        var out = Data()
        repeat {
            var b = UInt8(x % 128)
            x /= 128
            if x > 0 { b |= 0x80 }
            out.append(b)
        } while x > 0
        return out
    }
    private func frame(_ t: UInt8, _ f: UInt8, _ body: Data) -> Data {
        var d = Data([(t << 4) | f])
        d.append(rl(body.count))
        d.append(body)
        return d
    }
    private func connectPacket() -> Data {
        var b = str("MQTT")
        b.append(4)
        b.append(0x02)
        b.append(contentsOf: [0, 60])
        b.append(str("l360scr" + String(UUID().uuidString.prefix(6))))
        return frame(1, 0, b)
    }
    private func pubPacket(topic: String, payload: Data) -> Data {
        var b = str(topic)
        b.append(payload)
        return frame(3, 0, b)
    }
}
