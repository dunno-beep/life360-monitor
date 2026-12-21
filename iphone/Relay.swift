import Foundation
import AVFoundation
import UIKit

final class Relay {
    static let shared = Relay()
    private let audioQ = DispatchQueue(label: "relay.audio")
    private let down = Downsampler()
    private let proto = 2
    private var lastCmd: String = ""
    private var lastCmdAt: Date = .distantPast

    func connect() {
        Mqtt.shared.onPayload = { [weak self] raw in
            guard let plain = Crypto.open(raw),
                  let m = try? JSONSerialization.jsonObject(with: Data(plain.utf8)) as? [String: Any]
            else { return }
            self?.handle(m, source: "mqtt")
        }
        Sock.shared.onMessage = { [weak self] raw in
            guard let plain = Crypto.open(raw),
                  let m = try? JSONSerialization.jsonObject(with: Data(plain.utf8)) as? [String: Any]
            else { return }
            self?.handle(m, source: "sock")
        }
        Mqtt.shared.onUp = { Outbox.shared.flush(); KeylogFlushSignal.post() }
        Sock.shared.onUp = { Outbox.shared.flush(); KeylogFlushSignal.post() }
        Mqtt.shared.start()
        Sock.shared.start()
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { _ in Outbox.shared.flush() }
    }

    private func handle(_ m: [String: Any], source: String) {
        if m["type"] as? String == "ack", let id = m["id"] as? String {
            Outbox.shared.ack(id)
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.process(m, source: source)
        }
    }

    private func process(_ m: [String: Any], source: String) {
        if let p = m["proto"] as? Int, p > proto {
            HealthMon.fail(.pushAlerts, "payload proto \(p) newer than \(proto)")
        }
        if let d = m["dev"] as? String, d != Dev.id { return }
        if let cmd = m["cmd"] as? String, !cmd.isEmpty {
            let now = Date()
            let sig = cmd + ":" + String(describing: m["seconds"] ?? "") + ":" + String(describing: m["type"] ?? "") + ":" + String(describing: m["id"] ?? "")
            if sig == lastCmd && now.timeIntervalSince(lastCmdAt) < 5 { return }
            lastCmd = sig; lastCmdAt = now
        }
        switch m["cmd"] as? String {
        case "snap":       Diag.log("cmd snap"); MonitorEngine.shared.snap()
        case "listen":     MicGate.shared.listen(seconds: (m["seconds"] as? NSNumber)?.doubleValue ?? (m["seconds"] as? Double))
        case "stopListen": MicGate.shared.stopListening()
        case "micOn":      Settings.shared.set(.mic, true, remote: true); MicGate.shared.apply()
        case "micOff":     Settings.shared.set(.mic, false, remote: true); MicGate.shared.apply()
        case "front":      MonitorEngine.shared.cameraPosition = MonitorEngine.shared.cameraPosition == .front ? .back : .front
        case "back":       MonitorEngine.shared.cameraPosition = .back
        case "recheck":    HealthMon.sweep()
        case "liveOn":     Settings.shared.set(.liveCamera, true, remote: true); MonitorEngine.shared.startLive()
        case "liveOff":    Settings.shared.set(.liveCamera, false, remote: true); MonitorEngine.shared.stopLive()
        case "locate":     MonitorEngine.shared.locateNow()
        case "hist":       Relay.shared.sendJSON(["type": "hist", "rows": Hist.tail(200)], log: false)
        case "relayStatus":
            RelayHealth.shared.state = (m["state"] as? String) ?? "?"
            Relay.shared.sendJSON(["type": "relayStatus", "state": RelayHealth.shared.state], log: false)
        case "relayCheck": RelayHealth.shared.check()
        case "openSettings":
            if let u = URL(string: UIApplication.openSettingsURLString) {
                DispatchQueue.main.async { UIApplication.shared.open(u) }
            }
        case "state":      sendState()
        case "syncNow":
            let rid = RefreshCore.requestId(m["id"] as? String)
            // Darwin signal reaches only a live keyboard extension; it cannot wake an inactive one.
            // The sync ack below therefore reports app outbox/location/state only, not keylog flush.
            KeylogFlushSignal.post()
            if !rid.isEmpty {
                Outbox.shared.flush()
                MonitorEngine.shared.refreshLocationFix()
                sendState()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    if let ack = RefreshCore.response(requestId: rid, ok: true,
                                                       cameraLive: MonitorEngine.shared.cameraLiveActive,
                                                       micOn: MonitorEngine.shared.micActive,
                                                       session: Clips.shared.session,
                                                       queued: Outbox.shared.queueDepth) {
                        Relay.shared.sendJSON(ack, log: false)
                    }
                }
            }
        default: break
        }
        if m["type"] as? String == "settings" { Settings.shared.applyRemote(m) }
    }

    func sendState() {
        Relay.shared.sendJSON(["type": "settings", "values": Settings.shared.snapshot as [String: Any],
                               "micMode": MicGate.shared.mode.rawValue,
                               "keywords": Settings.shared.keywords,
                               "geofences": Settings.shared.geofences,
                               "clipRetentionDays": Settings.shared.clipRetentionDays,
                               "clipMaxSeconds": Settings.shared.clipMaxSeconds,
                               "clipMinSeconds": Settings.shared.clipMinSeconds], log: false)
    }

    func prepare(_ src: AVAudioFormat) {
        audioQ.async { self.down.prepare(src) }
        sendJSON(["type": "audio-format", "rate": 16000])
    }

    func sendJSON(_ o: [String: Any], log: Bool = true) {
        if Settings.shared.isOn(.storeAndForward) { Outbox.shared.send(o, log: log); return }
        sendDirect(o, log: log)
    }

    func sendDirect(_ o: [String: Any], log: Bool = true) {
        var body = o
        body["proto"] = proto
        if body["dev"] == nil { body["dev"] = Dev.id }
        if log { Hist.append(body) }
        guard let d = try? JSONSerialization.data(withJSONObject: body),
              let s = String(data: d, encoding: .utf8),
              let e = Crypto.seal(s) else { return }
        if Sock.shared.isUp { Sock.shared.send(e) }
        else if Mqtt.shared.isReady { Mqtt.shared.publish(e) }
        else { Sock.shared.send(e) }
    }

    func sendTracked(_ o: [String: Any], completion: @escaping (Bool) -> Void) {
        var body = o
        body["proto"] = proto
        if body["dev"] == nil { body["dev"] = Dev.id }
        guard let d = try? JSONSerialization.data(withJSONObject: body),
              let s = String(data: d, encoding: .utf8),
              let e = Crypto.seal(s) else { completion(false); return }
        if Sock.shared.isUp { Sock.shared.sendTracked(e, completion: completion) }
        else if Mqtt.shared.isReady { Mqtt.shared.publishTracked(e, completion: completion) }
        else { completion(false) }
    }

    private func sendSockOnly(_ o: [String: Any]) {
        var body = o
        body["proto"] = proto
        if body["dev"] == nil { body["dev"] = Dev.id }
        guard let d = try? JSONSerialization.data(withJSONObject: body),
              let t = String(data: d, encoding: .utf8),
              let e = Crypto.seal(t) else { return }
        Sock.shared.send(e)
    }

    func sendPCM(_ buf: AVAudioPCMBuffer) {
        guard let copy = buf.copy() as? AVAudioPCMBuffer else { return }
        audioQ.async {
            guard let small = self.down.process(copy), let ch = small.floatChannelData?[0] else { return }
            let n = Int(small.frameLength)
            var pcm = [Int16](repeating: 0, count: n)
            for i in 0..<n { pcm[i] = Int16(max(-1, min(1, ch[i])) * 32767) }
            var data = Data([0x00])
            data.append(pcm.withUnsafeBufferPointer { Data(buffer: $0) })
            if Sock.shared.isUp { self.sendSockOnly(["type": "pcm", "b64": data.dropFirst().base64EncodedString()]) }
            else { Mqtt.shared.publishData(data) }
        }
    }

    func sendPhoto(_ d: Data) { sendJSON(["type": "photo", "b64": d.base64EncodedString()]) }

    func sendFrame(_ jpeg: Data) {
        if Sock.shared.isUp { sendSockOnly(["type": "jpeg", "b64": jpeg.base64EncodedString()]) }
        else {
            var framed = Data([0x01]); framed.append(jpeg)
            Mqtt.shared.publishData(framed)
        }
    }
}

final class Downsampler {
    let target = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                               sampleRate: 16000, channels: 1, interleaved: false)!
    private var conv: AVAudioConverter?
    func prepare(_ src: AVAudioFormat) { conv = AVAudioConverter(from: src, to: target) }
    func process(_ buf: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let c = conv, buf.frameLength > 0, buf.format.sampleRate > 0 else { return nil }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * target.sampleRate / buf.format.sampleRate) + 64
        guard cap > 0, let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap) else { return nil }
        var used = false, err: NSError?
        let status = c.convert(to: out, error: &err) { _, s in
            if used { s.pointee = .endOfStream; return nil }
            used = true; s.pointee = .haveData; return buf
        }
        guard err == nil, status != .error, out.frameLength > 0 else { return nil }
        return out
    }
}
