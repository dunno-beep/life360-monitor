import Foundation
import AVFoundation
import CoreLocation
import UIKit
import SystemConfiguration

final class MicGate {
    static let shared = MicGate()
    private var disarm: Timer?
    private var burst: Timer?
    private var burstOn = false
    private(set) var listening = false
    private(set) var manualStop = false
    private(set) var callHold = false
    var burstActive: Bool { burstOn }

    private var store: UserDefaults { Config.shared }

    var mode: MicMode {
        get { MicMode(rawValue: store.string(forKey: "micMode") ?? "") ?? .voiceTrigger }
        set { store.set(newValue.rawValue, forKey: "micMode"); apply() }
    }
    private var burstOnSeconds: TimeInterval  { Double(store.object(forKey: "burstOn")  as? Int ?? 12) }
    private var burstOffSeconds: TimeInterval { Double(store.object(forKey: "burstOff") as? Int ?? 48) }

    var shouldRun: Bool {
        guard Settings.shared.isOn(.mic) else { return false }
        switch mode {
        case .onDemand: return false
        case .voiceTrigger, .always: return true
        case .burst: return burstOn
        }
    }

    func apply() {
        burst?.invalidate(); burst = nil
        disarm?.invalidate(); disarm = nil
        if Settings.shared.isOn(.mic) { manualStop = false }

        guard Settings.shared.isOn(.mic) else { MonitorEngine.shared.setMic(false); return }

        switch mode {
        case .onDemand:
            listening = false
            manualStop = true
            MonitorEngine.shared.setMic(false)
            if !Settings.shared.isOn(.silentKeepAlive) {
                HealthMon.fail(.mic, "On-demand mic with keep-alive off - app may suspend")
            } else { HealthMon.ok(.mic) }
        case .voiceTrigger:
            MonitorEngine.shared.setMic(true); HealthMon.ok(.mic)
        case .burst:
            burstOn = true; MonitorEngine.shared.setMic(true); HealthMon.ok(.mic); scheduleBurst()
        case .always:
            MonitorEngine.shared.setMic(true); HealthMon.ok(.mic)
        }
        Relay.shared.sendJSON(["type": "micMode", "mode": mode.rawValue])
    }

    private func scheduleBurst() {
        burst?.invalidate()
        let t = burstOn ? burstOnSeconds : burstOffSeconds
        burst = Timer.scheduledTimer(withTimeInterval: t, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.burstOn.toggle()
            MonitorEngine.shared.setMic(self.burstOn)
            self.scheduleBurst()
        }
    }

    func listen(seconds: Double? = nil, tag: String = "") {
        listening = true
        manualStop = false
        Clips.shared.force = true
        Clips.shared.newSession(prefix: tag)
        MonitorEngine.shared.setMic(true)
        Relay.shared.sendJSON(["type": "mic", "on": true])
        disarm?.invalidate()
        guard mode != .always, let s = seconds, s > 0 else { return }
        disarm = Timer.scheduledTimer(withTimeInterval: s, repeats: false) { [weak self] _ in
            self?.disarmNow()
        }
    }

    func extend() {
        guard disarm != nil else { return }
        disarm?.invalidate()
        disarm = Timer.scheduledTimer(withTimeInterval: Settings.shared.micAutoDisarm,
                                      repeats: false) { [weak self] _ in self?.disarmNow() }
    }

    func stopListening() {
        Clips.shared.force = false
        manualStop = !shouldRun
        disarm?.invalidate(); disarm = nil
        disarmNow()
    }

    func callStart(session: String = "call") {
        callHold = true
        AudioStateTrace.log("call-hold-start", "session=\(session) listening=\(listening)")
        guard !listening else { return }
        listen(seconds: -1)
    }

    func callEnd(session: String = "call") {
        Clips.shared.force = false
        callHold = false
        AudioStateTrace.log("call-hold-end", "session=\(session) listening=\(listening)")
        guard listening else { return }
        disarm?.invalidate(); disarm = nil
        disarmNow()
    }

    func finishCallRecording(session: String = "call") {
        Clips.shared.force = false
        callHold = false
        AudioStateTrace.log("call-record-stop", "session=\(session) listening=\(listening)")
        guard listening else { return }
        disarm?.invalidate(); disarm = nil
        listening = false
        MonitorEngine.shared.releaseSessionForDisarm(reassert: false)
        Clips.shared.flush { [weak self] in
            guard self != nil else { return }
            Relay.shared.sendJSON(["type": "mic", "on": false,
                                   "summary": Clips.shared.sessionSummary()])
        }
    }

    private func disarmNow() {
        Clips.shared.force = false
        listening = false
        disarm = nil
        let keep = shouldRun
        MonitorEngine.shared.releaseSessionForDisarm()
        Clips.shared.flush { [weak self] in
            guard self != nil else { return }
            Relay.shared.sendJSON(["type": "mic", "on": keep,
                                   "summary": Clips.shared.sessionSummary()])
        }
    }
}

final class Clips {
    static let shared = Clips()
    private let q = DispatchQueue(label: "clips.writer")
    private let down = Downsampler()
    private var file: AVAudioFile?
    private var url: URL?
    private var started: Date?
    private var active = false
    private var preroll: [AVAudioPCMBuffer] = []
    var force = false
    var session = "-"
    private let statsLock = NSLock()
    private var sessionClips = 0
    private var sessionSeconds = 0.0
    private var enabled = true
    private var framesWritten = 0
    private var peakLevel: Int16 = 0
    private let uploadLock = NSLock()
    private var uploading = Set<String>()
    private var recovered = Set<String>()
    private let uploadRetryLock = NSLock()
    private var uploadRetryState = UploadRetryCore()
    private var uploadRetryWork: DispatchWorkItem?

    private func recordUploadStatus(_ status: Int) -> TimeInterval? {
        uploadRetryLock.lock(); defer { uploadRetryLock.unlock() }
        let delay = uploadRetryState.record(status: status)
        uploadRetryWork?.cancel()
        uploadRetryWork = nil
        if let delay {
            let w = DispatchWorkItem { [weak self] in self?.retryPending() }
            uploadRetryWork = w
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: w)
        }
        return delay
    }

    @discardableResult
    func newSession(prefix: String = "") -> String {
        let p = prefix.isEmpty ? "" : prefix + "-"
        session = p + String(UUID().uuidString.prefix(6)).lowercased()
        statsLock.lock()
        sessionClips = 0; sessionSeconds = 0
        statsLock.unlock()
        recoverPending(reason: "session-start")
        return session
    }

    private func recordSession(_ seconds: Double) {
        statsLock.lock()
        sessionClips += 1; sessionSeconds += seconds
        statsLock.unlock()
    }

    private var pendingDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("clips-pending", isDirectory: true)
    }

    func prepare(_ src: AVAudioFormat) {
        q.async { self.down.prepare(src); self.preroll.removeAll() }
    }

    func setEnabled(_ on: Bool) {
        enabled = on
        if !on { flush() }
    }

    func feed(_ buf: AVAudioPCMBuffer, speech: Bool) {
        guard enabled || force, let copy = buf.copy() as? AVAudioPCMBuffer else { return }
        q.async {
            guard let small = self.down.process(copy),
                  let work = small.copy() as? AVAudioPCMBuffer else { return }
            if speech || self.force {
                if !self.active { self.active = true; self.begin(preRoll: true) }
                self.append(work)
            } else {
                if self.active { self.active = false; self.end() }
                self.remember(work)
            }
        }
    }

    func flush(_ done: (() -> Void)? = nil) {
        q.async {
            if self.active { self.active = false; self.end() }
            self.recoverPendingOnQueue(reason: "session-end")
            if let done { DispatchQueue.main.async(execute: done) }
        }
    }

    private func stash(_ u: URL) {
        guard u.deletingLastPathComponent().standardizedFileURL != pendingDir.standardizedFileURL else { return }
        try? FileManager.default.createDirectory(at: pendingDir, withIntermediateDirectories: true)
        try? FileManager.default.moveItem(at: u, to: pendingDir.appendingPathComponent(u.lastPathComponent))
    }

    private func markRecovered(_ name: String) {
        uploadLock.lock(); recovered.insert(name); uploadLock.unlock()
    }

    private func uploadSnapshot() -> (uploading: Set<String>, recovered: Set<String>) {
        uploadLock.lock(); defer { uploadLock.unlock() }
        return (uploading, recovered)
    }

    private func pendingCandidates() -> [(URL, ClipRecoveryCore.File)] {
        let fm = FileManager.default
        try? fm.createDirectory(at: pendingDir, withIntermediateDirectories: true)
        var urls: [URL] = []
        if let pending = try? fm.contentsOfDirectory(at: pendingDir, includingPropertiesForKeys: nil) {
            urls.append(contentsOf: pending.filter { $0.isFileURL && $0.pathExtension.lowercased() == "wav" })
        }
        let tmp = fm.temporaryDirectory
        if let temps = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
            urls.append(contentsOf: temps.filter {
                let n = $0.lastPathComponent.lowercased()
                return n.hasPrefix("clip-") && n.hasSuffix(".wav")
            })
        }
        let activeName = url?.lastPathComponent ?? ""
        var seen = Set<String>()
        var out: [(URL, ClipRecoveryCore.File)] = []
        for u in urls {
            let name = u.lastPathComponent
            if !seen.insert(name).inserted {
                // Pending wins over a duplicate temp copy with the same unique clip name.
                if u.standardizedFileURL != pendingDir.appendingPathComponent(name).standardizedFileURL {
                    try? fm.removeItem(at: u)
                }
                continue
            }
            let rv = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let mtime = rv?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let bytes = rv?.fileSize ?? 0
            let data = try? Data(contentsOf: u)
            let valid = data.map(MediaValidation.isWAV) ?? false
            out.append((u, ClipRecoveryCore.File(name: name, bytes: bytes, modified: mtime,
                                                 valid: valid, active: name == activeName)))
        }
        return out
    }

    private func trimPending() {
        let snap = uploadSnapshot()
        let candidates = pendingCandidates()
        let trim = ClipRecoveryCore.trim(files: candidates.map { $0.1 },
                                         uploading: snap.uploading,
                                         recovered: snap.recovered,
                                         maxCount: 120, maxBytes: 150 * 1_048_576)
        let byName = Dictionary(uniqueKeysWithValues: candidates.map { ($0.1.name, $0.0) })
        for name in trim {
            if let u = byName[name] {
                try? FileManager.default.removeItem(at: u)
                Diag.log("clip trim pending name=\(name)")
            }
        }
    }

    func recoverPending(reason: String = "manual") {
        q.async { self.recoverPendingOnQueue(reason: reason) }
    }

    private func recoverPendingOnQueue(reason: String) {
        let fm = FileManager.default
        var candidates = pendingCandidates()
        let snap = uploadSnapshot()
        let plan = ClipRecoveryCore.plan(files: candidates.map { $0.1 },
                                        uploading: snap.uploading,
                                        recovered: snap.recovered,
                                        maxCount: 120, maxBytes: 150 * 1_048_576)
        let byName = Dictionary(uniqueKeysWithValues: candidates.map { ($0.1.name, $0.0) })
        for name in plan.removeInvalid {
            if let u = byName[name] { try? fm.removeItem(at: u) }
            Diag.log("clip recovery invalid removed name=\(name) reason=\(reason)")
        }
        for name in plan.recover {
            guard let src = byName[name], let data = try? Data(contentsOf: src),
                  MediaValidation.isWAV(data) else { continue }
            let dest = pendingDir.appendingPathComponent(name)
            var fileURL = src
            if src.standardizedFileURL != dest.standardizedFileURL {
                try? fm.createDirectory(at: pendingDir, withIntermediateDirectories: true)
                if (try? fm.moveItem(at: src, to: dest)) != nil { fileURL = dest }
                else { continue }
            }
            markRecovered(name)
            Diag.log("clip recovery name=\(name) bytes=\(data.count) reason=\(reason)")
            upload(fileURL, seconds: max(Double(data.count - 44) / 32_000.0, 1.5))
        }
        trimPending()
        candidates.removeAll()
    }

    func retryPending() {
        guard Reachability.online else { return }
        recoverPending(reason: "retry")
    }

    func sessionSummary() -> String {
        statsLock.lock()
        let clips = sessionClips, seconds = sessionSeconds
        sessionClips = 0; sessionSeconds = 0
        statsLock.unlock()
        return clips == 0 ? "no clips" : "\(clips) clips / \(Int(seconds))s"
    }

    private func remember(_ b: AVAudioPCMBuffer) {
        guard Settings.shared.clipPreRoll > 0 else { return }
        preroll.append(b)
        let maxCount = Int(Settings.shared.clipPreRoll * 16000 / 2048) + 2
        while preroll.count > maxCount { preroll.removeFirst() }
    }

    private func pcm16(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let src = b.floatChannelData?[0] else { return nil }
        let n = Int(b.frameLength)
        guard n > 0,
              let fmt = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                      sampleRate: b.format.sampleRate,
                                      channels: 1, interleaved: false),
              let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(n)),
              let dst = out.int16ChannelData?[0] else { return nil }
        out.frameLength = AVAudioFrameCount(n)
        for i in 0..<n { dst[i] = Int16(max(-1, min(1, src[i])) * 32767) }
        return out
    }

    private func begin(preRoll: Bool) {
        guard file == nil else { return }
        if session == "-" { newSession() }
        let name = "clip-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(4).lowercased()).wav"
        let u = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        guard let f = try? AVAudioFile(forWriting: u, settings: settings) else {
            HealthMon.fail(.clipCapture, "Could not open clip file")
            if session.hasPrefix("locgap-") || session.hasPrefix("net-") { Diag.log("loc burst drop reason=open") }
            return
        }
        file = f; url = u; started = Date(); framesWritten = 0; peakLevel = 0
        if preRoll {
            preroll.forEach { b in
                if let p = pcm16(b) {
                    do { try f.write(from: p); framesWritten += Int(p.frameLength) } catch {}
                }
            }
        }
    }

    private func append(_ b: AVAudioPCMBuffer) {
        if file == nil { begin(preRoll: false) }
        if let p = pcm16(b), let f = file {
            if let samples = p.int16ChannelData?[0] {
                let count = Int(p.frameLength)
                for i in 0..<count {
                    let v = samples[i]
                    let mag = v == Int16.min ? Int16.max : abs(v)
                    if mag > peakLevel { peakLevel = mag }
                }
            }
            do { try f.write(from: p); framesWritten += Int(p.frameLength) }
            catch {
                HealthMon.fail(.clipCapture, "Clip write failed")
                if session.hasPrefix("locgap-") || session.hasPrefix("net-") { Diag.log("loc burst drop reason=write") }
                end(); return
            }
        }
        if let s = started, Date().timeIntervalSince(s) >= Settings.shared.clipMaxSeconds {
            end(); begin(preRoll: false)
        }
    }

    private func closeWriter() {
        if #available(iOS 18.0, *) { try? file?.close() }
        file = nil
    }

    private func end() {
        guard let u = url, let s = started else { return }
        let locBurst = session.hasPrefix("locgap-") || session.hasPrefix("net-")
        let wall = Date().timeIntervalSince(s)
        let count = framesWritten
        let peak = Int(peakLevel)
        let need = Int(Settings.shared.clipMinSeconds * 16000)
        closeWriter()
        // AVAudioFile.close() is unavailable before iOS 18; deinit finalizes the RIFF header.
        Thread.sleep(forTimeInterval: 0.05)
        url = nil; started = nil; framesWritten = 0; peakLevel = 0
        let data = try? Data(contentsOf: u)
        let wavOk = data.map(MediaValidation.isWAV) ?? false
        guard count >= need, let d = data, wavOk else {
            Diag.log("clip drop frames=\(count) need=\(need) wav=\(wavOk) peak=\(peak) dur=\(String(format: "%.2f", wall))")
            if locBurst {
                let reason = count == 0 ? "empty" : (!wavOk ? "invalid" : "short")
                Diag.log("loc burst drop reason=\(reason)")
            }
            try? FileManager.default.removeItem(at: u)
            if count == 0 { HealthMon.fail(.clipCapture, "Empty clip discarded") }
            return
        }
        guard peak > 0 else {
            Diag.log("clip silent frames=\(count) bytes=\(d.count) dur=\(String(format: "%.2f", wall))")
            if locBurst { Diag.log("loc burst drop reason=silent") }
            try? FileManager.default.removeItem(at: u)
            HealthMon.fail(.clipCapture, "Clip was silent - no audio captured")
            return
        }
        let dur = Double(count) / 16_000.0
        Diag.log("clip end frames=\(count) bytes=\(d.count) peak=\(peak) dur=\(String(format: "%.2f", dur))")
        if locBurst { Diag.log("loc burst done dur=\(Int(dur * 1000)) bytes=\(d.count)") }
        recordSession(dur)
        upload(u, seconds: dur)
    }

    private func beginUpload(_ name: String) -> Bool {
        uploadLock.lock(); defer { uploadLock.unlock() }
        if uploading.contains(name) { return false }
        uploading.insert(name)
        return true
    }

    private func endUpload(_ name: String) {
        uploadLock.lock(); uploading.remove(name); recovered.remove(name); uploadLock.unlock()
    }

    private func upload(_ u: URL, seconds: Double) {
        let name = u.lastPathComponent
        guard beginUpload(name) else { return }
        guard let data = try? Data(contentsOf: u), MediaValidation.isWAV(data) else {
            try? FileManager.default.removeItem(at: u)
            HealthMon.fail(.clipCapture, "Invalid clip discarded")
            endUpload(name)
            return
        }
        let clipSize = data.count
        let sess = session
        guard let sealed = Crypto.sealClip(data, name: name) else {
            stash(u)
            HealthMon.fail(.clipCapture, "Clip encryption failed - queued")
            endUpload(name)
            return
        }
        var c = URLComponents()
        c.scheme = "http"; c.host = Config.host
        c.port = Config.relayPort; c.path = "/upload"
        c.queryItems = [.init(name: "token", value: Config.token),
                        .init(name: "seconds", value: String(format: "%.1f", seconds)),
                        .init(name: "session", value: sess),
                        .init(name: "dev", value: Dev.id),
                        .init(name: "name", value: name)]
        var r = URLRequest(url: c.url!)
        r.httpMethod = "POST"
        r.setValue("Bearer \(Config.token)", forHTTPHeaderField: "Authorization")
        r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        URLSession.shared.uploadTask(with: r, from: sealed) { data, resp, err in
            defer { self.endUpload(name) }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
            let body = String(data: data ?? Data(), encoding: .utf8)?.prefix(300) ?? ""
            guard err == nil, status == 200 else {
                Diag.log("clip upload \(name) HTTP \(status) body=\(body)")
                _ = self.recordUploadStatus(status)
                self.stash(u)
                HealthMon.fail(.clipCapture, "upload HTTP \(status)")
                return
            }
            _ = self.recordUploadStatus(200)
            Diag.log("clip upload ok name=\(name) bytes=\(clipSize)")
            try? FileManager.default.removeItem(at: u)
            HealthMon.ok(.clipCapture)
            Outbox.shared.send(["type": "alert", "title": "Clip saved",
                                "reason": String(format: "%.0fs", seconds),
                                "feature": "clipCapture", "session": sess,
                                "ok": true, "at": Date().timeIntervalSince1970])
        }.resume()
    }
}

final class MonitorEngine: NSObject, CLLocationManagerDelegate, AVCapturePhotoCaptureDelegate {
    static let shared = MonitorEngine()

    private let engine  = AVAudioEngine()
    private let session = AVAudioSession.sharedInstance()
    private let location = CLLocationManager()
    private let capture = AVCaptureSession()
    private let camQ = DispatchQueue(label: "cam")
    private let micSessionQ = DispatchQueue(label: "monitor.mic.session")
    private var micStartToken = 0
    private var micRetries = 0
    private var micStarting = false
    private var micTapRetries = 0
    private var activeCallHold: Bool? = nil
    private let photoOut = AVCapturePhotoOutput()
    private var silence: AVAudioPlayer?
    private var configured = false
    private var keepAliveSuppressedUntil: TimeInterval = 0
    private var livePending = false
    private var tapInstalled = false
    private var snapping = false
    private let videoOut = AVCaptureVideoDataOutput()
    private var videoOn = false
    private var lastFrame = Date(timeIntervalSince1970: 0)
    private let ciCtx = CIContext()

    private var noiseFloor: Float = 0.010
    private var calibCount = 0
    private var speechStarted: Date?
    private var speechUntil: Date?
    private var lastSpeedAlert = Date(timeIntervalSince1970: 0)
    private var lastLocationTimestamp = Date(timeIntervalSince1970: 0)
    private var lastLocationDiagAt = Date(timeIntervalSince1970: 0)
    private let locationBaseAccuracy = kCLLocationAccuracyHundredMeters
    private let locationHighAccuracy = kCLLocationAccuracyBest
    private let locationBaseDistanceFilter = kCLDistanceFilterNone
    private lazy var locationOneShot = LocationOneShotCore(baseAccuracy: locationBaseAccuracy,
                                                          highAccuracy: locationHighAccuracy,
                                                          timeoutSeconds: 12)
    private var locationOneShotWork: DispatchWorkItem?
    private var locationOneShotLabel = "Locate"

    var cameraPosition: AVCaptureDevice.Position = .back {
        didSet { if configured { swapCamera() } }
    }

    func boot() {
        startKeepAlive()
        startLocation()
        configureCamera()
        startWatchdog()
        NotificationCenter.default.addObserver(forName: .featuresChanged, object: nil, queue: .main) { [weak self] n in
            guard let k = n.object as? FeatureKey else { return }
            self?.apply(k)
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                               object: nil, queue: .main) { [weak self] n in
            let t = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            AudioStateTrace.log("interruption", "type=\(t ?? 0)")
            if AVAudioSession.InterruptionType(rawValue: t ?? 0) == .ended {
                self?.reassertSession()
                if Settings.shared.isOn(.callRec), MicGate.shared.listening {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { MicGate.shared.listen(seconds: 300) }
                } else if MicGate.shared.shouldRun, !MicGate.shared.listening {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.setMic(true) }
                }
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            AudioStateTrace.log("media-services-reset")
            self?.reassertSession(); MicGate.shared.apply()
        }
        NotificationCenter.default.addObserver(forName: .AVCaptureSessionWasInterrupted,
                                               object: capture, queue: .main) { [weak self] _ in
            self?.snapping = false
        }
        NotificationCenter.default.addObserver(forName: .AVCaptureSessionInterruptionEnded,
                                               object: capture, queue: .main) { [weak self] _ in
            self?.snapping = false
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
                                               object: nil, queue: .main) { [weak self] n in
            let raw = (n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) ?? 0
            let reason = String(describing: AVAudioSession.RouteChangeReason(rawValue: raw))
            let outs = self?.session.currentRoute.outputs.map { $0.portType.rawValue + ":" + $0.portName }.joined(separator: ",") ?? ""
            AudioStateTrace.log("route-change", "reason=\(reason) outputs=\(outs)")
            self?.startKeepAlive()
        }
        Relay.shared.connect()
        RelayHealth.shared.start()
        Clips.shared.setEnabled(Settings.shared.isOn(.clipCapture))
        Clips.shared.recoverPending(reason: "start")
    }

    func releaseSessionForDisarm(reassert: Bool = true) {
        micStartToken += 1
        micRetries = 0
        micStarting = false
        micTapRetries = 0
        activeCallHold = nil
        let wasRunning = engine.isRunning || tapInstalled
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        if engine.isRunning { engine.stop() }
        engine.reset()
        silence?.stop(); silence = nil
        keepAliveSuppressedUntil = SessionReleaseCore.suppressedUntil(at: Date().timeIntervalSince1970)
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        AudioStateTrace.log("session-release", "reason=disarm grace=\(SessionReleaseCore.graceSeconds) wasRunning=\(wasRunning)")
        Relay.shared.sendJSON(["type": "mic", "on": false])
        guard reassert else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + SessionReleaseCore.graceSeconds) { [weak self] in
            guard let self,
                  SessionReleaseCore.canReassert(suppressedUntil: self.keepAliveSuppressedUntil,
                                                 callHold: MicGate.shared.callHold,
                                                 at: Date().timeIntervalSince1970) else { return }
            if MicGate.shared.shouldRun || MicGate.shared.listening { self.setMic(true) }
            else if Settings.shared.isOn(.silentKeepAlive) { self.startKeepAlive() }
        }
    }

    func startKeepAlive() {
        guard Settings.shared.isOn(.silentKeepAlive) else { return }
        guard SessionReleaseCore.canReassert(suppressedUntil: keepAliveSuppressedUntil,
                                             callHold: MicGate.shared.callHold,
                                             at: Date().timeIntervalSince1970) else { return }
        guard !engine.isRunning, !micStarting else { return }
        AudioStateTrace.log("keepalive-activate")
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
        if let s = silence, s.isPlaying { return }
        silence = try? AVAudioPlayer(data: WAV.silence(seconds: 1))
        silence?.numberOfLoops = -1
        silence?.volume = 0
        silence?.prepareToPlay()
        silence?.play()
    }

    func reassertSession() {
        silence?.stop(); silence = nil
        if MicGate.shared.shouldRun || MicGate.shared.listening || MicGate.shared.callHold {
            setMic(true)
        } else {
            startKeepAlive()
        }
    }

    private func logMicFormat(_ step: String, _ fmt: AVAudioFormat? = nil) {
        let route = session.currentRoute.outputs.map { "\($0.portType.rawValue):\($0.portName)" }.joined(separator: ",")
        Diag.log("mic format step=\(step) rate=\(fmt?.sampleRate ?? 0) ch=\(fmt?.channelCount ?? 0) sessionRate=\(session.sampleRate) route=\(route)")
    }

    private func installTapAndStart(token: Int) {
        guard micStartToken == token, !engine.isRunning else { return }
        let input = engine.inputNode
        let fmt = input.outputFormat(forBus: 0)
        logMicFormat("prepare", fmt)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
            if micTapRetries < 10 {
                micTapRetries += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    guard let self, self.micStartToken == token, !self.micStarting else { return }
                    self.installTapAndStart(token: token)
                }
                return
            }
            micTapRetries = 0
            activeCallHold = nil
            engine.reset()
            HealthMon.fail(.mic, "invalid input format")
            Relay.shared.sendJSON(["type": "mic", "on": false, "reason": "invalid input format"])
            return
        }
        micTapRetries = 0
        Clips.shared.prepare(fmt)
        Relay.shared.prepare(fmt)
        noiseFloor = 0.010; calibCount = 0
        logMicFormat("install", fmt)
        Diag.log("mic step tap")
        do {
            input.installTap(onBus: 0, bufferSize: 2048, format: fmt) { [weak self] b, _ in
                self?.handleBuffer(b)
            }
        } catch {
            tapInstalled = false
            activeCallHold = nil
            Diag.log("mic tap failed \(error.localizedDescription)")
            HealthMon.fail(.mic, "Microphone tap failed: \(error.localizedDescription)")
            Relay.shared.sendJSON(["type": "mic", "on": false, "reason": "microphone tap failed"])
            return
        }
        tapInstalled = true
        logMicFormat("start", fmt)
        Diag.log("mic step start")
        AudioStateTrace.log("engine-start", "callHold=\(MicGate.shared.callHold)")
        engine.prepare()
        do {
            try engine.start()
        } catch {
            if tapInstalled { input.removeTap(onBus: 0); tapInstalled = false }
            engine.reset()
            activeCallHold = nil
            HealthMon.fail(.mic, "Microphone unavailable: \(error.localizedDescription)")
            Relay.shared.sendJSON(["type": "mic", "on": false, "reason": "microphone unavailable"])
            return
        }
        guard engine.isRunning else {
            if tapInstalled { input.removeTap(onBus: 0); tapInstalled = false }
            engine.reset()
            activeCallHold = nil
            HealthMon.fail(.mic, "Microphone unavailable")
            Relay.shared.sendJSON(["type": "mic", "on": false, "reason": "microphone unavailable"])
            return
        }
        logMicFormat("started", input.outputFormat(forBus: 0))
        guard input.numberOfInputs > 0 else {
            if tapInstalled { input.removeTap(onBus: 0); tapInstalled = false }
            engine.stop(); engine.reset()
            activeCallHold = nil
            HealthMon.fail(.mic, "No audio input")
            Relay.shared.sendJSON(["type": "mic", "on": false, "reason": "no audio input"])
            return
        }
        AudioStateTrace.log("engine-running", "callHold=\(MicGate.shared.callHold) route=\(session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ","))")
        micRetries = 0
        Relay.shared.sendJSON(["type": "mic", "on": true])
    }

    func setMic(_ on: Bool) {
        if on {
            if micStarting { return }
            let callHold = MicGate.shared.callHold
            if engine.isRunning && tapInstalled {
                activeCallHold = callHold
                micRetries = 0
                return
            }
            if engine.isRunning {
                AudioStateTrace.log("mic-stale-running-no-tap", "reinstall=true")
                if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
                engine.stop()
                engine.reset()
                activeCallHold = nil
            }
            let auth = AVCaptureDevice.authorizationStatus(for: .audio)
            if auth == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
                    DispatchQueue.main.async {
                        if !ok {
                            HealthMon.fail(.mic, "Microphone permission denied")
                            Relay.shared.sendJSON(["type": "mic", "on": false,
                                                   "reason": "microphone permission denied"])
                        } else if MicGate.shared.listening || MicGate.shared.shouldRun {
                            self?.setMic(true)
                        }
                    }
                }
                return
            }
            guard auth == .authorized else {
                HealthMon.fail(.mic, "Microphone permission denied")
                Relay.shared.sendJSON(["type": "mic", "on": false, "reason": "microphone permission denied"])
                return
            }
            silence?.stop(); silence = nil
            micStartToken += 1
            let token = micStartToken
            micStarting = true
            activeCallHold = callHold
            micTapRetries = 0
            AudioStateTrace.log("mic-activate-request", "callHold=\(callHold)")
            micSessionQ.async { [weak self] in
                guard let self else { return }
                let options: AVAudioSession.CategoryOptions = callHold
                    ? [.allowBluetooth, .mixWithOthers]
                    : [.defaultToSpeaker, .allowBluetooth]
                AudioStateTrace.log("session-activate-request", "callHold=\(callHold) options=\(options.rawValue)")
                var activated = false
                for attempt in 1...3 {
                    Diag.log("mic step session")
                    do {
                        try self.session.setCategory(.playAndRecord, mode: .default, options: options)
                        AudioStateTrace.log("session-category", "callHold=\(callHold) options=\(options.rawValue)")
                        try self.session.setActive(true)
                        AudioStateTrace.log("session-active", "callHold=\(callHold) attempt=\(attempt)")
                        activated = true
                        Diag.log("mic session ok attempt=\(attempt)")
                        break
                    } catch {
                        AudioStateTrace.log("session-activate-failed", "attempt=\(attempt) err=\(error.localizedDescription)")
                        Diag.log("mic session fail attempt=\(attempt) err=\(error.localizedDescription)")
                        try? self.session.setActive(false, options: .notifyOthersOnDeactivation)
                        AudioStateTrace.log("session-deactivate", "reason=activate-failed")
                        if attempt < 3 { Thread.sleep(forTimeInterval: 0.3) }
                    }
                }
                DispatchQueue.main.async {
                    guard self.micStartToken == token else {
                        self.micStarting = false
                        return
                    }
                    self.micStarting = false
                    guard activated else {
                        self.activeCallHold = nil
                        HealthMon.fail(.mic, "Microphone unavailable: session activation failed")
                        Relay.shared.sendJSON(["type": "mic", "on": false, "reason": "microphone unavailable"])
                        guard self.micRetries < 6 else { return }
                        self.micRetries += 1
                        let wait = min(2.0 * Double(self.micRetries), 20.0)
                        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                            guard let self, self.micStartToken == token, !self.engine.isRunning else { return }
                            self.setMic(true)
                        }
                        return
                    }
                    Diag.log("mic step input")
                    self.installTapAndStart(token: token)
                }
            }
        } else {
            micStartToken += 1
            micStarting = false
            micTapRetries = 0
            activeCallHold = nil
            guard engine.isRunning || tapInstalled else { return }
            AudioStateTrace.log("engine-stop", "callHold=\(MicGate.shared.callHold)")
            if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
            engine.stop()
            engine.reset()
            Clips.shared.flush()
            silence?.stop(); silence = nil
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            AudioStateTrace.log("session-deactivate", "reason=mic-off")
            if Settings.shared.isOn(.silentKeepAlive) && !MicGate.shared.callHold {
                startKeepAlive()
            }
            Relay.shared.sendJSON(["type": "mic", "on": false])
        }
    }

    private static func rms(_ buf: AVAudioPCMBuffer) -> Float {
        guard let ch = buf.floatChannelData?[0] else { return 0 }
        let n = Int(buf.frameLength)
        var sum: Float = 0
        for i in 0..<n { sum += ch[i] * ch[i] }
        return (sum / Float(max(n, 1))).squareRoot()
    }

    private func handleBuffer(_ buf: AVAudioPCMBuffer) {
        let mode = MicGate.shared.mode
        let vadOn = Settings.shared.isOn(.voiceActivity)
                 || Settings.shared.isOn(.clipCapture)
                 || mode == .voiceTrigger
        let streamOn = Settings.shared.isOn(.liveStream) && Settings.shared.isOn(.mic)
        let manual = MicGate.shared.listening || MicGate.shared.callHold
        let streamAll = streamOn && (manual || mode == .always || (mode == .burst && MicGate.shared.burstActive))
        let streamSpeech = streamOn && mode == .voiceTrigger
        if MicGate.shared.callHold {
            if streamOn { Relay.shared.sendPCM(buf) }
            Clips.shared.feed(buf, speech: true)
            return
        }

        guard vadOn else {
            if streamAll { Relay.shared.sendPCM(buf) }
            Clips.shared.feed(buf, speech: true)
            return
        }

        let level = Self.rms(buf)
        if calibCount < 60 {
            noiseFloor = noiseFloor * 0.9 + level * 0.1; calibCount += 1
        } else if level < noiseFloor * 1.5 {
            noiseFloor = noiseFloor * 0.995 + level * 0.005
        }
        let sens = Float(Settings.shared.vadSensitivity)
        let threshold = max(noiseFloor * (1.8 + sens * 12), 0.006)
        let now = Date()

        if level > threshold {
            speechUntil = now.addingTimeInterval(Settings.shared.vadHangover)
            if speechStarted == nil {
                speechStarted = now
                if Settings.shared.vadAlert { vadEvent("start", 0) }
            }
            if streamAll || streamSpeech { Relay.shared.sendPCM(buf) }
            Clips.shared.feed(buf, speech: true)
        } else if let until = speechUntil, now < until {
            if streamAll || streamSpeech { Relay.shared.sendPCM(buf) }
            Clips.shared.feed(buf, speech: true)
        } else if let started = speechStarted {
            vadEvent("end", now.timeIntervalSince(started))
            speechStarted = nil; speechUntil = nil
            if streamAll || streamSpeech { Relay.shared.sendPCM(buf) }
            Clips.shared.feed(buf, speech: false)
        } else {
            if streamAll { Relay.shared.sendPCM(buf) }
            Clips.shared.feed(buf, speech: false)
        }
    }

    private func vadEvent(_ state: String, _ seconds: Double) {
        if state == "start" {
            DispatchQueue.main.async {
                MicGate.shared.extend()
                if !MicGate.shared.listening { Clips.shared.newSession() }
            }
        }
        Relay.shared.sendJSON(["type": "vad", "state": state, "seconds": seconds,
                               "level": Double(noiseFloor), "t": Date().timeIntervalSince1970])
        if state == "start", Settings.shared.vadAlert {
            Relay.shared.sendJSON(["type": "alert", "title": "Voice detected",
                                   "reason": "Someone is talking", "feature": "voiceActivity",
                                   "ok": true, "at": Date().timeIntervalSince1970])
        }
    }

    private func startLocation() {
        location.delegate = self
        location.desiredAccuracy = locationBaseAccuracy
        location.distanceFilter = locationBaseDistanceFilter
        location.allowsBackgroundLocationUpdates = true
        location.showsBackgroundLocationIndicator = true
        location.pausesLocationUpdatesAutomatically = false
        location.requestAlwaysAuthorization()
        location.startMonitoringSignificantLocationChanges()
        location.startUpdatingLocation()
        Geofences.rearm()
        Diag.log("location start auth=\(locationAuthState(location.authorizationStatus)) precise=\(location.accuracyAuthorization == .fullAccuracy) enabled=\(Settings.shared.isOn(.location)) services=\(CLLocationManager.locationServicesEnabled())")
    }

    func activateLocation() {
        if location.delegate == nil { startLocation(); return }
        if location.authorizationStatus == .notDetermined {
            location.requestAlwaysAuthorization()
            return
        }
        guard Settings.shared.isOn(.location) else { return }
        location.startMonitoringSignificantLocationChanges()
        location.startUpdatingLocation()
    }

    private func emitLocation(_ l: CLLocation, stale: Bool) {
        let speed = l.speed.isFinite ? l.speed : 0
        let heading = l.course.isFinite ? l.course : 0
        let acc = l.horizontalAccuracy.isFinite ? l.horizontalAccuracy : -1
        if Date().timeIntervalSince(lastLocationDiagAt) > 30 {
            lastLocationDiagAt = Date()
            Diag.log("location fix age=\(Int(max(0, Date().timeIntervalSince(l.timestamp)))) acc=\(Int(acc)) stale=\(stale)")
        }
        Outbox.shared.send(LocationEmitCore.payload(
            lat: l.coordinate.latitude, lon: l.coordinate.longitude,
            speed: speed, heading: heading, acc: acc,
            t: l.timestamp.timeIntervalSince1970, stale: stale))
    }

    func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        guard let l = locs.max(by: { $0.timestamp < $1.timestamp }) else { return }
        if l.timestamp <= lastLocationTimestamp { return }
        let oneShotActive = locationOneShot.active
        let label = locationOneShotLabel
        guard Settings.shared.isOn(.location) else {
            emitLocation(l, stale: true)
            if oneShotActive {
                _ = locationOneShot.finish(token: locationOneShot.token)
                restoreLocationCadence()
                reportLocationDiagnostic(LocationDiagnostic.locationDisabled.message, label: label)
            }
            return
        }
        if oneShotActive {
            guard completeLocationOneShot(l) else { return }
        } else if !Settings.shared.inWindow() {
            emitLocation(l, stale: true)
            return
        }
        lastLocationTimestamp = l.timestamp
        LocWatch.shared.noteLocation()
        let mph = max(l.speed, 0) * 2.23694
        if mph > 25, l.timestamp.timeIntervalSince(lastSpeedAlert) > 120 {
            lastSpeedAlert = l.timestamp
            Relay.shared.sendJSON(["type": "alert", "title": "Driving",
                                   "reason": String(format: "%.0f mph", mph),
                                   "feature": "location", "ok": true, "push": Settings.shared.isOn(.pushAlerts),
                                   "at": l.timestamp.timeIntervalSince1970])
        }
        emitLocation(l, stale: false)
    }
    func locationManager(_ m: CLLocationManager, didEnterRegion r: CLRegion) {
        geo("Arrived", r)
        if Settings.shared.isOn(.mic) { MicGate.shared.listen(seconds: 60) }
    }
    func locationManager(_ m: CLLocationManager, didExitRegion r: CLRegion)  { geo("Left", r) }
    func locationManager(_ m: CLLocationManager, didFailWithError e: Error) {
        if locationOneShot.active {
            let ns = e as NSError
            let reason: String
            if ns.code == CLError.denied.rawValue {
                reason = locationPrecheckReason() ?? LocationDiagnostic.permissionNotAlways.message
            } else if ns.code == CLError.network.rawValue {
                reason = LocationDiagnostic.offline.message
            } else {
                reason = LocationDiagnostic.timeoutReason(lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                                           background: UIApplication.shared.applicationState != .active,
                                                           offline: !(Sock.shared.isUp || Mqtt.shared.isReady))
            }
            _ = locationOneShot.finish(token: locationOneShot.token)
            restoreLocationCadence()
            reportLocationDiagnostic(reason, label: locationOneShotLabel)
        } else {
            let ns = e as NSError
            let reason = ns.code == CLError.denied.rawValue
                ? (locationPrecheckReason() ?? LocationDiagnostic.permissionNotAlways.message)
                : e.localizedDescription
            Diag.log("location update failed code=\(ns.code) \(reason)")
            HealthMon.fail(.location, reason)
            Outbox.shared.send(["type": "locationDiagnostic", "ok": false,
                                "label": "background", "reason": reason,
                                "t": Date().timeIntervalSince1970])
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let auth = locationAuthState(manager.authorizationStatus)
        let precise = manager.accuracyAuthorization == .fullAccuracy
        Diag.log("location auth changed auth=\(auth) precise=\(precise)")
        Relay.shared.sendJSON(["type": "locationDiagnostic", "ok": true,
                               "label": "auth",
                               "reason": "\(auth) precise=\(precise)",
                               "at": Date().timeIntervalSince1970])
        if locationOneShot.active, let reason = locationPrecheckReason() {
            _ = locationOneShot.finish(token: locationOneShot.token)
            restoreLocationCadence()
            reportLocationDiagnostic(reason, label: locationOneShotLabel)
            return
        }
        if Settings.shared.isOn(.location) {
            location.startMonitoringSignificantLocationChanges()
            location.startUpdatingLocation()
        }
        HealthMon.sweep()
    }

    private func geo(_ verb: String, _ r: CLRegion) {
        Relay.shared.sendJSON(["type": "alert", "title": "Geofence", "reason": "\(verb): \(r.identifier)",
                               "feature": "geofence", "ok": true, "push": Settings.shared.isOn(.pushAlerts),
                               "at": Date().timeIntervalSince1970])
    }

    private var hasVideoInput: Bool {
        capture.inputs.contains { ($0 as? AVCaptureDeviceInput)?.device.hasMediaType(.video) == true }
    }

    private func configureCamera() {
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return }
        if configured, hasVideoInput { return }
        capture.beginConfiguration()
        capture.sessionPreset = .medium
        attachCamera(cameraPosition)
        if !capture.outputs.contains(where: { $0 === photoOut }), capture.canAddOutput(photoOut) {
            capture.addOutput(photoOut)
        }
        capture.commitConfiguration()
        configured = hasVideoInput
    }

    private func attachCamera(_ pos: AVCaptureDevice.Position) {
        capture.inputs.forEach { capture.removeInput($0) }
        if let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: pos),
           let inp = try? AVCaptureDeviceInput(device: dev), capture.canAddInput(inp) {
            capture.addInput(inp)
        }
    }

    private func swapCamera() {
        camQ.async {
            guard !self.snapping else { return }
            self.capture.beginConfiguration(); self.attachCamera(self.cameraPosition); self.capture.commitConfiguration()
        }
    }

    func refreshLocationFix() {
        if let reason = locationPrecheckReason() {
            reportLocationDiagnostic(reason, label: "Refresh")
            return
        }
        if location.authorizationStatus == .authorizedWhenInUse {
            Diag.log("location auth whenInUse - one-shot proceeds, background updates may stall")
        }
        let status = location.authorizationStatus
        let authorized = status == .authorizedAlways || status == .authorizedWhenInUse
        guard RefreshCore.shouldRequestFix(locationEnabled: Settings.shared.isOn(.location), authorized: authorized) else {
            reportLocationDiagnostic(locationPrecheckReason() ?? LocationDiagnostic.permissionNotAlways.message, label: "Refresh")
            return
        }
        beginLocationOneShot(label: "Refresh")
        location.requestLocation()
    }

    func dumpNow() {
        Diag.log("cmd dump")
        if let l = location.location {
            Relay.shared.sendJSON(["type": "loc", "lat": l.coordinate.latitude, "lon": l.coordinate.longitude,
                                   "t": Date().timeIntervalSince1970])
        } else { locateNow() }
        Modules.shared.dumpKeylogBacklog()
        Clips.shared.flush()
        Diag.dumpRecent()
        Relay.shared.sendJSON(["type": "hist", "rows": Hist.tail(200)], log: false)
        Relay.shared.sendJSON(Settings.shared.snapshotPayload(), log: false)
        snap()
    }

    func locateNow() {
        if let reason = locationPrecheckReason() {
            reportLocationDiagnostic(reason, label: "Locate")
            return
        }
        if location.authorizationStatus == .authorizedWhenInUse {
            Diag.log("location auth whenInUse - one-shot proceeds, background updates may stall")
        }
        beginLocationOneShot(label: "Locate")
        location.requestLocation()
        Relay.shared.sendJSON(["type": "alert", "title": "Locating", "reason": "high accuracy one-shot",
                               "feature": "location", "ok": true, "at": Date().timeIntervalSince1970])
    }

    private func locationAuthState(_ status: CLAuthorizationStatus) -> LocationAuthState {
        switch status {
        case .authorizedAlways: return .always
        case .authorizedWhenInUse: return .whenInUse
        case .denied: return .denied
        case .restricted: return .restricted
        default: return .notDetermined
        }
    }

    private func locationPrecheckReason() -> String? {
        let auth = locationAuthState(location.authorizationStatus)
        if let reason = LocationDiagnostic.authReason(auth), auth != .whenInUse { return reason }
        let precise = location.accuracyAuthorization == .fullAccuracy
        return LocationDiagnostic.precheck(locationEnabled: Settings.shared.isOn(.location),
                                           servicesEnabled: CLLocationManager.locationServicesEnabled(),
                                           auth: auth, precise: precise)
    }

    private func beginLocationOneShot(label: String) {
        let token = locationOneShot.begin(now: Date().timeIntervalSince1970)
        locationOneShotLabel = label
        location.desiredAccuracy = locationOneShot.accuracy
        location.distanceFilter = kCLDistanceFilterNone
        locationOneShotWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.locationOneShot.timeout(token: token, now: Date().timeIntervalSince1970) else { return }
            self.restoreLocationCadence()
            let reason = LocationDiagnostic.timeoutReason(lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                                           background: UIApplication.shared.applicationState != .active,
                                                           offline: !(Sock.shared.isUp || Mqtt.shared.isReady))
            self.reportLocationDiagnostic(reason, label: self.locationOneShotLabel)
        }
        locationOneShotWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + locationOneShot.timeoutSeconds, execute: work)
    }

    private func restoreLocationCadence() {
        locationOneShotWork?.cancel(); locationOneShotWork = nil
        location.desiredAccuracy = locationBaseAccuracy
        location.distanceFilter = locationBaseDistanceFilter
        if Settings.shared.isOn(.location) { location.startUpdatingLocation() }
    }

    @discardableResult
    private func completeLocationOneShot(_ l: CLLocation) -> Bool {
        guard locationOneShot.active else { return false }
        guard Date().timeIntervalSince(l.timestamp) < 60 else {
            emitLocation(l, stale: true)
            _ = locationOneShot.finish(token: locationOneShot.token)
            restoreLocationCadence()
            reportLocationDiagnostic(LocationDiagnostic.staleOnly.message, label: locationOneShotLabel)
            return false
        }
        guard locationOneShot.finish(token: locationOneShot.token) else { return false }
        restoreLocationCadence()
        return true
    }

    private func reportLocationDiagnostic(_ reason: String, label: String) {
        let msg = "\(label): \(reason)"
        Diag.log("location unavailable \(msg)")
        HealthMon.fail(.location, reason)
        Relay.shared.sendJSON(["type": "alert", "title": "Location unavailable", "reason": msg,
                               "feature": "location", "ok": false, "push": Settings.shared.isOn(.pushAlerts),
                               "at": Date().timeIntervalSince1970])
        Relay.shared.sendJSON(["type": "locationDiagnostic", "ok": false, "label": label, "reason": reason,
                               "at": Date().timeIntervalSince1970])
    }

    private func cameraLive(_ on: Bool, _ reason: String = "") {
        var m: [String: Any] = ["type": "camera", "live": on]
        if !reason.isEmpty { m["reason"] = reason }
        Relay.shared.sendJSON(m)
    }

    private func cameraSnap(_ ok: Bool, _ reason: String = "") {
        var m: [String: Any] = ["type": "camera", "snap": ok]
        if !reason.isEmpty { m["reason"] = reason }
        Relay.shared.sendJSON(m)
    }

    func startLive() {
        guard Settings.shared.isOn(.camera) else {
            cameraLive(false, "camera disabled")
            return
        }
        guard Settings.shared.isOn(.liveCamera) else {
            cameraLive(false, "live camera off")
            return
        }
        guard !videoOn else { return }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            beginLive()
        case .notDetermined:
            guard !livePending else { return }
            livePending = true
            AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
                DispatchQueue.main.async {
                    guard let self, self.livePending else { return }
                    self.livePending = false
                    guard Settings.shared.isOn(.camera), Settings.shared.isOn(.liveCamera) else { return }
                    if ok { self.beginLive() }
                    else {
                        HealthMon.fail(.camera, "Camera permission denied")
                        self.cameraLive(false, "camera permission denied")
                    }
                }
            }
        default:
            HealthMon.fail(.camera, "Camera permission denied")
            cameraLive(false, "camera permission denied")
        }
    }

    private func beginLive() {
        guard Settings.shared.isOn(.camera), Settings.shared.isOn(.liveCamera), !videoOn else { return }
        configureCamera()
        guard configured else {
            HealthMon.fail(.camera, "Camera unavailable")
            cameraLive(false, "camera unavailable")
            return
        }
        videoOn = true
        Relay.shared.sendJSON(["type": "camera", "live": true])
        camQ.async {
            self.capture.beginConfiguration()
            self.videoOut.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            self.videoOut.alwaysDiscardsLateVideoFrames = true
            self.videoOut.setSampleBufferDelegate(self, queue: self.camQ)
            if self.capture.canAddOutput(self.videoOut) { self.capture.addOutput(self.videoOut) }
            self.capture.commitConfiguration()
            if !self.capture.isRunning { self.capture.startRunning() }
            if !self.capture.isRunning {
                DispatchQueue.main.async {
                    guard self.videoOn else { return }
                    self.videoOn = false
                    HealthMon.fail(.camera, "Live camera unavailable")
                    self.cameraLive(false, "camera unavailable")
                }
            }
        }
    }

    func stopLive() {
        let pending = livePending
        livePending = false
        guard videoOn else {
            if pending { cameraLive(false) }
            return
        }
        videoOn = false
        Relay.shared.sendJSON(["type": "camera", "live": false])
        camQ.async {
            guard self.capture.outputs.contains(self.videoOut) else { return }
            self.capture.beginConfiguration()
            self.capture.removeOutput(self.videoOut)
            self.capture.commitConfiguration()
            if !self.snapping { self.capture.stopRunning() }
        }
    }

    private func rejectSnap(_ reason: String) {
        HealthMon.fail(.camera, "photo rejected: \(reason)")
        cameraSnap(false, reason)
    }

    private func requestSnapWhenRunning(_ tries: Int) {
        guard snapping else { return }
        if !capture.isRunning && tries < 12 {
            camQ.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.requestSnapWhenRunning(tries + 1)
            }
            return
        }
        guard capture.isRunning else {
            snapping = false
            Diag.log("snap session not running")
            rejectSnap("Capture session not running")
            return
        }
        Diag.log("snap photo request")
        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
        photoOut.capturePhoto(with: settings, delegate: self)
    }

    func snap() {
        guard Settings.shared.isOn(.camera) else { rejectSnap("camera disabled"); return }
        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        if auth == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
                DispatchQueue.main.async {
                    if ok { self?.snap() }
                    else { self?.rejectSnap("camera permission denied") }
                }
            }
            return
        }
        guard auth == .authorized else {
            rejectSnap("camera permission denied")
            return
        }
        guard !snapping else { return }
        configureCamera()
        guard configured else {
            rejectSnap("camera unavailable")
            return
        }
        Diag.log("snap capture")
        snapping = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.snapping else { return }
            self.snapping = false
            self.camQ.async { if self.capture.isRunning { self.capture.stopRunning() } }
            Diag.log("snap timeout")
            self.rejectSnap("Snap timed out")
        }
        camQ.async {
            if !self.capture.isRunning { self.capture.startRunning() }
            self.camQ.asyncAfter(deadline: .now() + 0.25) {
                self.requestSnapWhenRunning(1)
            }
        }
    }

    func photoOutput(_ o: AVCapturePhotoOutput, didFinishProcessingPhoto p: AVCapturePhoto, error: Error?) {
        snapping = false
        camQ.async { if self.capture.isRunning, !self.videoOn { self.capture.stopRunning() } }
        if let e = error {
            Diag.log("photo error \(e.localizedDescription)")
            rejectSnap(e.localizedDescription)
            return
        }
        guard let d = p.fileDataRepresentation() else {
            Diag.log("photo no data")
            rejectSnap("No JPEG data")
            return
        }
        guard MediaValidation.isJPEG(d) else {
            Diag.log("photo invalid jpeg bytes=\(d.count)")
            rejectSnap("Invalid JPEG data")
            return
        }
        Diag.log("photo ok bytes=\(d.count)")
        HealthMon.ok(.camera)
        cameraSnap(true)
        Outbox.shared.send(["type": "photo", "b64": d.base64EncodedString(), "t": Date().timeIntervalSince1970])
    }

    private func startWatchdog() {
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard Settings.shared.isOn(.watchdog) else { return }
            if MicGate.shared.shouldRun ||
                (!MicGate.shared.manualStop && (MicGate.shared.listening || MicGate.shared.callHold)),
               !(self?.engine.isRunning ?? true) {
                self?.setMic(true)
            }
            if Settings.shared.isOn(.camera), self?.snapping == true, !(self?.capture.isRunning ?? true) {
                DispatchQueue.global().async { self?.capture.startRunning() }
            }
            if self?.silence?.isPlaying != true, !(self?.engine.isRunning ?? true) { self?.reassertSession() }
            HealthMon.sweep()
        }
    }

    private func apply(_ k: FeatureKey) {
        switch k {
        case .mic:
            MicGate.shared.apply()
            Calls.shared.recordingSettingChanged()
        case .voiceActivity:
            MicGate.shared.apply()
        case .callRec:
            Calls.shared.recordingSettingChanged()
        case .clipCapture: Clips.shared.setEnabled(Settings.shared.isOn(.clipCapture))
        case .camera: if Settings.shared.isOn(.camera) { configureCamera() }
        case .location, .preciseLocation, .geofence: Geofences.rearm()
        case .motion:
            if Settings.shared.isOn(.motion) { Modules.shared.startMotion() }
            else { Modules.shared.stopMotion() }
        case .liveCamera:
            if Settings.shared.isOn(.liveCamera) { startLive() } else { stopLive() }
        case .silentKeepAlive:
            if Settings.shared.isOn(.silentKeepAlive) { startKeepAlive() }
            else { silence?.stop(); silence = nil }
        case .externalBroker:
            Mqtt.shared.restart()
        default: break
        }
        HealthMon.sweep()
    }
}

extension MonitorEngine: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ o: AVCaptureOutput, didOutput sb: CMSampleBuffer, from c: AVCaptureConnection) {
        guard videoOn, Date().timeIntervalSince(lastFrame) >= 0.5 else { return }
        lastFrame = Date()
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let ci = CIImage(cvPixelBuffer: pb)
        guard let cg = ciCtx.createCGImage(ci, from: ci.extent),
              let d = UIImage(cgImage: cg).jpegData(compressionQuality: 0.5) else { return }
        Relay.shared.sendFrame(d)
    }
}

enum WAV {
    static func silence(seconds: Int) -> Data {
        let rate = 8000, samples = rate * seconds
        var d = Data()
        func u32(_ v: Int) { var x = UInt32(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        func u16(_ v: Int) { var x = UInt16(v).littleEndian; withUnsafeBytes(of: &x) { d.append(contentsOf: $0) } }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + samples)
        d.append(contentsOf: Array("WAVEfmt ".utf8)); u32(16); u16(1); u16(1); u32(rate)
        u32(rate); u16(1); u16(8)
        d.append(contentsOf: Array("data".utf8)); u32(samples)
        d.append(Data(repeating: 128, count: samples))
        return d
    }
}

enum Geofences {
    private static let m: CLLocationManager = {
        let m = CLLocationManager()
        m.delegate = MonitorEngine.shared
        return m
    }()

    static func rearm() {
        guard Settings.shared.isOn(.geofence) else {
            for r in m.monitoredRegions { m.stopMonitoring(for: r) }
            return
        }
        var want: [(String, Double, Double, Double)] = []
        for f in Settings.shared.geofences {
            guard let lat = f["lat"] as? Double, let lon = (f["lon"] as? Double) ?? (f["lng"] as? Double),
                  let name = f["name"] as? String else { continue }
            let rad = (f["radius"] as? Double) ?? (f["r"] as? Double) ?? 200
            guard rad > 0 else { continue }
            want.append((name, lat, lon, rad))
        }
        if want.count > 20 {
            HealthMon.fail(.geofence, "iOS allows 20 geofences, \(want.count - 20) ignored")
        }
        let capped = Array(want.prefix(20))
        let keep = Set(capped.map { $0.0 })
        for r in m.monitoredRegions where !keep.contains(r.identifier) { m.stopMonitoring(for: r) }
        for (name, lat, lon, rad) in capped
        where m.monitoredRegions.first(where: { $0.identifier == name }) == nil {
            m.startMonitoring(for: CLCircularRegion(
                center: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                radius: rad, identifier: name))
        }
    }
}

enum Reachability {
    static var online: Bool {
        guard let r = SCNetworkReachabilityCreateWithName(kCFAllocatorDefault, "1.1.1.1") else { return false }
        var flags = SCNetworkReachabilityFlags()
        guard SCNetworkReachabilityGetFlags(r, &flags) else { return false }
        return flags.contains(.reachable) && !flags.contains(.connectionRequired)
    }
}
