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
    private(set) var lastTrigger: TimeInterval = 0
    private var callCore = CallAudioCore()
    private var callStartWork: DispatchWorkItem?
    private var callRestoreWork: DispatchWorkItem?
    private var callRestoreGen = 0
    var burstActive: Bool { burstOn }
    var callActive: Bool { callCore.hasActiveCall }
    var callRecording: Bool { callCore.isRecordingCall }
    var callAudioUnavailable: Bool { callCore.recordUnavailable }
    var callSuppressed: Bool { callCore.hasActiveCall || callCore.restorePending }

    private var store: UserDefaults { UserDefaults(suiteName: Config.appGroup) ?? .standard }

    var mode: MicMode {
        get { MicMode(rawValue: store.string(forKey: "micMode") ?? "") ?? .voiceTrigger }
        set { store.set(newValue.rawValue, forKey: "micMode"); apply() }
    }
    private var burstOnSeconds: TimeInterval  { Double(store.object(forKey: "burstOn")  as? Int ?? 12) }
    private var burstOffSeconds: TimeInterval { Double(store.object(forKey: "burstOff") as? Int ?? 48) }

    var cooldownActiveNow: Bool {
        MicDisarm.cooldownActive(now: Date().timeIntervalSince1970,
                                 lastTrigger: lastTrigger,
                                 cooldown: Settings.shared.micCooldown)
    }

    var shouldRun: Bool {
        guard Settings.shared.isOn(.mic) else { return false }
        switch mode {
        case .onDemand: return false
        case .voiceTrigger, .always: return true
        case .burst: return burstOn
        }
    }

    func apply() {
        guard !callSuppressed else { return }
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
            guard let self, !self.callSuppressed else { return }
            self.burstOn.toggle()
            MonitorEngine.shared.setMic(self.burstOn)
            self.scheduleBurst()
        }
    }

    func listen(seconds: Double? = nil) {
        guard !callSuppressed else { return }
        listening = true
        manualStop = false
        Clips.shared.newSession()
        MonitorEngine.shared.setMic(true)
        Relay.shared.sendJSON(["type": "mic", "on": true])
        disarm?.invalidate()
        lastTrigger = Date().timeIntervalSince1970
        switch MicDisarm.plan(mode: mode, seconds: seconds, cooldown: Settings.shared.micCooldown) {
        case .none:
            return
        case .disarm(let after):
            disarm = Timer.scheduledTimer(withTimeInterval: after, repeats: false) { [weak self] _ in
                self?.disarmNow()
            }
        }
    }

    func extend() {
        guard !callSuppressed, disarm != nil else { return }
        disarm?.invalidate()
        disarm = Timer.scheduledTimer(withTimeInterval: Settings.shared.micAutoDisarm,
                                      repeats: false) { [weak self] _ in self?.disarmNow() }
    }

    func stopListening() {
        guard !callSuppressed else { return }
        manualStop = !shouldRun
        disarm?.invalidate(); disarm = nil
        disarmNow()
    }

    // Called once when CallKit reports the first active call. All automatic mic,
    // watchdog, keep-alive and audio-session work is suppressed until the last
    // call ends and the route settles.
    func callStart(id: UUID, direction: String, recordCalls: Bool) {
        let key = id.uuidString
        guard callCore.beginCall(id: key, mode: mode, listening: listening, manualStop: manualStop) else { return }
        callRestoreGen += 1
        callRestoreWork?.cancel(); callRestoreWork = nil
        burst?.invalidate(); burst = nil
        disarm?.invalidate(); disarm = nil
        callStartWork?.cancel(); callStartWork = nil
        MonitorEngine.shared.suspendForCall()
        callHold = false
        guard callCore.planCallRecording(callID: key, direction: direction, recordCalls: recordCalls) else {
            Relay.shared.sendJSON(["type": "mic", "on": false, "reason": "call active - microphone suppressed"])
            return
        }
        callHold = true
        Clips.shared.beginCallSession(callID: key, direction: direction)
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.callCore.hasActiveCall, self.callCore.isRecordingCall,
                  Settings.shared.isOn(.callRec) else { return }
            MonitorEngine.shared.setMic(true, callRecording: true)
        }
        callStartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + CallAudioCore.callStartReconcileDelay, execute: work)
    }

    // Called only when CallKit reports that no active calls remain.
    func callEnd() {
        guard callCore.hasActiveCall else { return }
        callStartWork?.cancel(); callStartWork = nil
        let wasRecording = callCore.isRecordingCall
        callHold = false
        MonitorEngine.shared.suspendForCall()
        if wasRecording { Clips.shared.finishCallSession() }
        for key in Array(callCore.activeCalls) { _ = callCore.endCall(id: key) }
        guard callCore.planRestore() else { return }
        scheduleCallRestore()
    }

    func callMicStarted() {
        guard callCore.hasActiveCall, callCore.isRecordingCall else { return }
        callCore.markRecordingAvailable()
    }

    func callAudioUnavailable(_ detail: String = "") {
        guard callCore.hasActiveCall, callCore.isRecordingCall else { return }
        callHold = false
        let first = callCore.markRecordingUnavailable()
        guard first else { return }
        let message = "call audio unavailable"
        Diag.log("\(message) detail=\(detail)")
        HealthMon.fail(.callRec, message)
        Relay.shared.sendJSON(["type": "mic", "on": false, "reason": message])
        Relay.shared.sendJSON(["type": "alert", "title": "Call recording unavailable",
                               "reason": message, "feature": "callRec", "ok": false,
                               "push": Settings.shared.isOn(.pushAlerts),
                               "at": Date().timeIntervalSince1970])
    }

    func noteRouteChange() {
        guard !callCore.hasActiveCall else { return }
        if callCore.restorePending { scheduleCallRestore() }
    }

    func callRecSettingChanged() {
        guard !Settings.shared.isOn(.callRec), callCore.hasActiveCall, callCore.isRecordingCall else { return }
        callStartWork?.cancel(); callStartWork = nil
        callHold = false
        MonitorEngine.shared.suspendForCall()
        Clips.shared.finishCallSession()
    }

    private func scheduleCallRestore() {
        callRestoreGen += 1
        let gen = callRestoreGen
        callRestoreWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.callRestoreGen == gen, !self.callCore.hasActiveCall else { return }
            self.performCallRestore()
        }
        callRestoreWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + CallAudioCore.routeSettleDelay, execute: work)
    }

    private func performCallRestore() {
        guard let previous = callCore.consumeRestore() else { return }
        callHold = false
        if let previousMode = previous.mode {
            store.set(previousMode.rawValue, forKey: "micMode")
        }
        if previous.manualStop {
            manualStop = true
            listening = false
            MonitorEngine.shared.setMic(false)
            MonitorEngine.shared.startKeepAlive()
            return
        }
        manualStop = false
        listening = previous.listening
        apply()
        if previous.listening && !listening {
            listening = true
            MonitorEngine.shared.setMic(true)
        }
    }

    private func disarmNow() {
        guard !callSuppressed else { return }
        listening = false
        disarm = nil
        let keep = !MicDisarm.release(shouldRun: shouldRun, cooldownActive: cooldownActiveNow)
        if !keep { MonitorEngine.shared.setMic(false) }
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
    var session = "-"
    private var callID = ""
    private var callDirection = ""
    private var capturedAt: Double = 0
    private let statsLock = NSLock()
    private var sessionClips = 0
    private var sessionSeconds = 0.0
    private var enabled = true
    private var framesWritten = 0
    private let uploadLock = NSLock()
    private var uploading = Set<String>()
    private var deliveredHashes: Set<String> = Clips.loadDelivered()

    private struct ClipMeta: Codable {
        var session: String
        var capturedAt: Double
        var direction: String
        var callID: String
        var recovered: Bool
        var hash: String
    }

    private static var documentsDir: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private static func loadDelivered() -> Set<String> {
        guard let data = try? Data(contentsOf: documentsDir.appendingPathComponent("clips-delivered.json")),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
        return Set(arr)
    }

    @discardableResult
    func newSession() -> String {
        session = String(UUID().uuidString.prefix(6)).lowercased()
        callID = ""
        callDirection = ""
        statsLock.lock()
        sessionClips = 0; sessionSeconds = 0
        statsLock.unlock()
        return session
    }

    func beginCallSession(callID: String, direction: String) {
        session = callID
        self.callID = callID
        self.callDirection = direction
        statsLock.lock()
        sessionClips = 0; sessionSeconds = 0
        statsLock.unlock()
    }

    func finishCallSession() {
        flush { [weak self] in
            self?.callID = ""
            self?.callDirection = ""
        }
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

    private func sidecar(_ u: URL) -> URL { u.appendingPathExtension("json") }

    private func writeMeta(_ u: URL, _ meta: ClipMeta) {
        guard let data = try? JSONEncoder().encode(meta) else { return }
        try? data.write(to: sidecar(u), options: .atomic)
    }

    private func readMeta(_ u: URL) -> ClipMeta? {
        guard let data = try? Data(contentsOf: sidecar(u)) else { return nil }
        return try? JSONDecoder().decode(ClipMeta.self, from: data)
    }

    private func markDelivered(_ hash: String) {
        guard !hash.isEmpty else { return }
        uploadLock.lock()
        deliveredHashes.insert(hash)
        let out = Array(deliveredHashes)
        uploadLock.unlock()
        if let data = try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted]) {
            try? data.write(to: Self.documentsDir.appendingPathComponent("clips-delivered.json"), options: .atomic)
        }
    }

    private func deliveredSnapshot() -> Set<String> {
        uploadLock.lock(); defer { uploadLock.unlock() }
        return deliveredHashes
    }

    func prepare(_ src: AVAudioFormat) {
        q.async { self.down.prepare(src); self.preroll.removeAll() }
    }

    func setEnabled(_ on: Bool) {
        enabled = on
        if !on { flush() }
    }

    func feed(_ buf: AVAudioPCMBuffer, speech: Bool) {
        guard enabled, let copy = buf.copy() as? AVAudioPCMBuffer else { return }
        q.async {
            guard let small = self.down.process(copy),
                  let work = small.copy() as? AVAudioPCMBuffer else { return }
            if speech {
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
            if let done { DispatchQueue.main.async(execute: done) }
        }
    }

    private func isCallPending(_ f: URL) -> Bool {
        if f.lastPathComponent.contains("-call-") { return true }
        if let m = readMeta(f), !m.callID.isEmpty || !m.direction.isEmpty { return true }
        return false
    }

    private func stash(_ u: URL, meta: ClipMeta? = nil) {
        let fm = FileManager.default
        let dest = pendingDir.appendingPathComponent(u.lastPathComponent)
        if u.standardizedFileURL != dest.standardizedFileURL {
            guard u.deletingLastPathComponent().standardizedFileURL != pendingDir.standardizedFileURL else { return }
            try? fm.createDirectory(at: pendingDir, withIntermediateDirectories: true)
            try? fm.removeItem(at: dest)
            try? fm.moveItem(at: u, to: dest)
            if fm.fileExists(atPath: sidecar(u).path) {
                try? fm.removeItem(at: sidecar(dest))
                try? fm.moveItem(at: sidecar(u), to: sidecar(dest))
            }
        }
        if let meta { writeMeta(dest, meta) }
        trimPending()
    }

    private func trimPending() {
        let fm = FileManager.default
        guard let all = try? fm.contentsOfDirectory(at: pendingDir,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
        let files = all.filter { $0.pathExtension.lowercased() == "wav" }
        let sorted = files.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }
        var total = sorted.reduce(0) { $0 + Int((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        var count = sorted.count
        for f in sorted {
            if count <= 40 && total <= 50 * 1_048_576 { break }
            if isCallPending(f) { continue }
            total -= Int((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            count -= 1
            try? fm.removeItem(at: f)
            try? fm.removeItem(at: sidecar(f))
        }
        if count > 40 || total > 50 * 1_048_576 {
            Diag.log("pending clips over cap — retained unuploaded call recordings count=\(count) bytes=\(total)")
        }
    }

    private func reportRecovery(_ name: String, _ reason: String) {
        let msg = "clip unrecoverable: \(name) — \(reason)"
        Diag.log(msg)
        Relay.shared.sendJSON(["type": "alert", "title": "Clip unrecoverable", "reason": msg,
                               "feature": "clipRecovery", "ok": false, "push": false,
                               "at": Date().timeIntervalSince1970])
    }

    func recoverPending() {
        recoverSources(includeTemp: true, markRecovered: true, limit: nil)
    }

    func retryPending() {
        recoverSources(includeTemp: false, markRecovered: false, limit: 5)
    }

    private func recoverSources(includeTemp: Bool, markRecovered: Bool, limit: Int?) {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
        var dirs: [(URL, Bool)] = []
        if includeTemp { dirs.append((tempDir, true)) }
        dirs.append((pendingDir, false))

        // Inventory first: read and classify every candidate before any cleanup/trim.
        var candidates: [(URL, Data, ClipRecoveryValidation, ClipMeta)] = []
        var invalid: [(URL, String)] = []
        var sidecars: [URL] = []
        let delivered = deliveredSnapshot()
        var seenHashes = delivered
        let minSeconds = Settings.shared.clipMinSeconds

        for (dir, isTemp) in dirs {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for item in items where item.pathExtension.lowercased() == "json" && isTemp == false {
                sidecars.append(item)
            }
            let files = items.filter { $0.pathExtension.lowercased() == "wav" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for u in files {
                if let activeURL = url, activeURL.standardizedFileURL == u.standardizedFileURL { continue }
                let data: Data
                do { data = try Data(contentsOf: u) } catch {
                    invalid.append((u, "unreadable")); continue
                }
                let validation = ClipRecoveryCore.validate(data, minSeconds: minSeconds)
                let modified = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                var meta = readMeta(u) ?? ClipMeta(
                    session: "-",
                    capturedAt: ClipRecoveryCore.capturedAt(name: u.lastPathComponent, modified: modified),
                    direction: ClipRecoveryCore.direction(name: u.lastPathComponent),
                    callID: ClipRecoveryCore.callID(name: u.lastPathComponent),
                    recovered: false,
                    hash: "")
                if meta.capturedAt <= 0 { meta.capturedAt = ClipRecoveryCore.capturedAt(name: u.lastPathComponent, modified: modified) }
                if meta.direction.isEmpty { meta.direction = ClipRecoveryCore.direction(name: u.lastPathComponent) }
                if meta.callID.isEmpty { meta.callID = ClipRecoveryCore.callID(name: u.lastPathComponent) }
                if (meta.session.isEmpty || meta.session == "-") && !meta.callID.isEmpty { meta.session = meta.callID }
                if markRecovered { meta.recovered = true }
                candidates.append((u, data, validation, meta))
            }
        }

        // Report invalid candidates after the full inventory.
        for (u, reason) in invalid {
            reportRecovery(u.lastPathComponent, reason)
            try? fm.removeItem(at: u)
            try? fm.removeItem(at: sidecar(u))
        }
        let validNames = Set(candidates.map { $0.0.lastPathComponent })
        for sc in sidecars where !validNames.contains(sc.deletingPathExtension().lastPathComponent) {
            let name = sc.deletingPathExtension().lastPathComponent
            reportRecovery(name, ClipRecoveryReason.alreadyTrimmed.rawValue)
            try? fm.removeItem(at: sc)
        }

        var uploads: [(URL, Double, ClipMeta)] = []
        for (u, _, validation, meta) in candidates {
            switch validation {
            case .unrecoverable(let reason):
                reportRecovery(u.lastPathComponent, reason)
                try? fm.removeItem(at: u)
                try? fm.removeItem(at: sidecar(u))
            case .valid(let seconds, let hash):
                if seenHashes.contains(hash) {
                    try? fm.removeItem(at: u)
                    try? fm.removeItem(at: sidecar(u))
                    continue
                }
                seenHashes.insert(hash)
                var m = meta
                m.hash = hash
                uploads.append((u, seconds, m))
            }
        }
        uploads.sort { a, b in
            if a.2.capturedAt != b.2.capturedAt { return a.2.capturedAt < b.2.capturedAt }
            return a.0.lastPathComponent < b.0.lastPathComponent
        }
        let chosen = limit.map { Array(uploads.prefix($0)) } ?? uploads
        for (u, seconds, meta) in chosen { upload(u, seconds: seconds, meta: meta) }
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
        capturedAt = Date().timeIntervalSince1970
        let name: String
        if !callID.isEmpty {
            let dir = callDirection.isEmpty ? "unknown" : callDirection
            name = "clip-call-\(dir)-\(Int(capturedAt))-\(UUID().uuidString.prefix(4).lowercased()).wav"
        } else {
            name = "clip-\(Int(capturedAt))-\(UUID().uuidString.prefix(4).lowercased()).wav"
        }
        let u = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        guard let f = try? AVAudioFile(forWriting: u, settings: settings) else {
            HealthMon.fail(.clipCapture, "Could not open clip file"); return
        }
        file = f; url = u; started = Date(); framesWritten = 0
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
            do { try f.write(from: p); framesWritten += Int(p.frameLength) }
            catch { HealthMon.fail(.clipCapture, "Clip write failed"); end(); return }
        }
        if let s = started, Date().timeIntervalSince(s) >= Settings.shared.clipMaxSeconds {
            end(); begin(preRoll: false)
        }
    }

    private func closeWriter() {
        // AVAudioFile.close() is iOS 18+. On 17 the deinit finalizes the RIFF header,
        // so dropping the last reference is the close. Both must run before the read.
        if #available(iOS 18.0, *) { try? file?.close() }
        file = nil
    }

    private func end() {
        guard let u = url, let s = started else { return }
        let dur = Date().timeIntervalSince(s)
        let count = framesWritten
        let need = Int(Settings.shared.clipMinSeconds * 16000)
        closeWriter()
        url = nil; started = nil; framesWritten = 0
        let data = try? Data(contentsOf: u)
        let wavOk = data.map(MediaValidation.isWAV) ?? false
        guard count >= need, let d = data, wavOk else {
            Diag.log("clip drop frames=\(count) need=\(need) wav=\(wavOk) dur=\(String(format: "%.2f", dur))")
            try? FileManager.default.removeItem(at: u)
            if count == 0 { HealthMon.fail(.clipCapture, "Empty clip discarded") }
            return
        }
        Diag.log("clip end frames=\(count) bytes=\(d.count) dur=\(String(format: "%.2f", dur))")
        recordSession(dur)
        let meta = ClipMeta(session: session, capturedAt: capturedAt > 0 ? capturedAt : s.timeIntervalSince1970,
                            direction: callDirection, callID: callID, recovered: false, hash: "")
        upload(u, seconds: dur, meta: meta)
    }

    private func beginUpload(_ name: String) -> Bool {
        uploadLock.lock(); defer { uploadLock.unlock() }
        if uploading.contains(name) { return false }
        uploading.insert(name)
        return true
    }

    private func endUpload(_ name: String) {
        uploadLock.lock(); uploading.remove(name); uploadLock.unlock()
    }

    private func upload(_ u: URL, seconds: Double, meta input: ClipMeta? = nil) {
        let name = u.lastPathComponent
        guard beginUpload(name) else { return }
        guard let data = try? Data(contentsOf: u), MediaValidation.isWAV(data) else {
            try? FileManager.default.removeItem(at: u)
            try? FileManager.default.removeItem(at: sidecar(u))
            HealthMon.fail(.clipCapture, "Invalid clip discarded")
            endUpload(name)
            return
        }
        let hash = ClipRecoveryCore.hash(data)
        var meta = input ?? ClipMeta(session: session, capturedAt: capturedAt > 0 ? capturedAt : Date().timeIntervalSince1970,
                                     direction: callDirection, callID: callID, recovered: false, hash: hash)
        meta.hash = hash
        if meta.capturedAt <= 0 { meta.capturedAt = Date().timeIntervalSince1970 }
        writeMeta(u, meta)
        guard let sealed = Crypto.sealClip(data, name: name) else {
            stash(u, meta: meta)
            HealthMon.fail(.clipCapture, "Clip encryption failed - queued")
            endUpload(name)
            return
        }
        var c = URLComponents()
        c.scheme = "http"; c.host = Config.host
        c.port = Config.relayPort; c.path = "/upload"
        var items: [URLQueryItem] = [
            .init(name: "token", value: Config.token),
            .init(name: "seconds", value: String(format: "%.1f", seconds)),
            .init(name: "session", value: meta.session),
            .init(name: "dev", value: Dev.id),
            .init(name: "name", value: name),
            .init(name: "capturedAt", value: String(format: "%.3f", meta.capturedAt)),
            .init(name: "hash", value: meta.hash),
            .init(name: "recovered", value: meta.recovered ? "true" : "false")
        ]
        if !meta.callID.isEmpty { items.append(.init(name: "call", value: meta.callID)) }
        if !meta.direction.isEmpty { items.append(.init(name: "direction", value: meta.direction)) }
        if !meta.callID.isEmpty { items.append(.init(name: "audioScope", value: "local-only")) }
        c.queryItems = items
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
                self.stash(u, meta: meta)
                HealthMon.fail(.clipCapture, err?.localizedDescription ?? "Upload HTTP \(status) - queued")
                return
            }
            self.markDelivered(meta.hash)
            try? FileManager.default.removeItem(at: u)
            try? FileManager.default.removeItem(at: self.sidecar(u))
            HealthMon.ok(.clipCapture)
            Outbox.shared.send(["type": "alert", "title": meta.recovered ? "Recovered clip saved" : "Clip saved",
                                "reason": String(format: "%.0fs", seconds) + (meta.direction.isEmpty ? "" : " \(meta.direction)") + (meta.callID.isEmpty ? "" : " (local-only audio)"),
                                "feature": "clipCapture", "session": meta.session,
                                "call": meta.callID, "direction": meta.direction,
                                "recovered": meta.recovered,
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
    private var micStarting = false
    private let photoOut = AVCapturePhotoOutput()
    private var silence: AVAudioPlayer?
    private var configured = false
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

    var cameraLiveActive: Bool { videoOn }
    var micActive: Bool { engine.isRunning }

    func boot() {
        Calls.shared.boot()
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
            if AVAudioSession.InterruptionType(rawValue: t ?? 0) == .ended {
                guard !MicGate.shared.callSuppressed else { return }
                self?.reassertSession()
                if MicGate.shared.shouldRun, !MicGate.shared.listening {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                        guard let self, !MicGate.shared.callSuppressed else { return }
                        self.setMic(true)
                    }
                }
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard !MicGate.shared.callSuppressed else { return }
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
                                               object: nil, queue: .main) { [weak self] _ in
            MicGate.shared.noteRouteChange()
            guard !MicGate.shared.callSuppressed else { return }
            self?.startKeepAlive()
        }
        Relay.shared.connect()
        RelayHealth.shared.start()
        Clips.shared.recoverPending()
        Clips.shared.setEnabled(Settings.shared.isOn(.clipCapture))
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { _ in Clips.shared.retryPending() }
    }

    func suspendForCall() {
        micStartToken += 1
        micStarting = false
        if engine.isRunning { engine.stop() }
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        Clips.shared.flush()
        silence?.stop(); silence = nil
    }

    func startKeepAlive() {
        guard !MicGate.shared.callSuppressed else { return }
        guard Settings.shared.isOn(.silentKeepAlive) else { return }
        guard !engine.isRunning, !micStarting else { return }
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
        guard !MicGate.shared.callSuppressed else { return }
        silence?.stop(); silence = nil
        if (MicGate.shared.shouldRun && !MicGate.shared.cooldownActiveNow) || MicGate.shared.listening {
            setMic(true)
        } else {
            startKeepAlive()
        }
    }

    func setMic(_ on: Bool, callRecording: Bool = false) {
        let isCallAttempt = callRecording && MicGate.shared.callRecording
        if MicGate.shared.callSuppressed && !isCallAttempt { return }
        if on {
            guard !engine.isRunning else {
                if isCallAttempt { MicGate.shared.callMicStarted() }
                return
            }
            let auth = AVCaptureDevice.authorizationStatus(for: .audio)
            if auth == .notDetermined {
                AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
                    DispatchQueue.main.async {
                        if !ok {
                            if isCallAttempt {
                                MicGate.shared.callAudioUnavailable("microphone permission denied")
                            } else {
                                HealthMon.fail(.mic, "Microphone permission denied")
                                Relay.shared.sendJSON(["type": "mic", "on": false,
                                                       "reason": "microphone permission denied"])
                            }
                        } else if isCallAttempt {
                            if MicGate.shared.callRecording { self?.setMic(true, callRecording: true) }
                        } else if MicGate.shared.listening || MicGate.shared.shouldRun {
                            self?.setMic(true)
                        }
                    }
                }
                return
            }
            guard auth == .authorized else {
                if isCallAttempt {
                    MicGate.shared.callAudioUnavailable("microphone permission denied")
                } else {
                    HealthMon.fail(.mic, "Microphone permission denied")
                    Relay.shared.sendJSON(["type": "mic", "on": false, "reason": "microphone permission denied"])
                }
                return
            }
            silence?.stop(); silence = nil
            micStartToken += 1
            let token = micStartToken
            micStarting = true
            micSessionQ.async { [weak self] in
                guard let self else { return }
                var activated = false
                let attempts = isCallAttempt ? CallAudioCore.maxRecordingAttempts : 3
                for attempt in 1...attempts {
                    Diag.log("mic step session")
                    do {
                        // Never force speakerphone; preserve the active call output route.
                        try self.session.setCategory(.playAndRecord, mode: .default,
                                                    options: [.allowBluetooth, .mixWithOthers])
                        try self.session.setActive(true)
                        activated = true
                        Diag.log("mic session ok attempt=\(attempt)")
                        break
                    } catch {
                        Diag.log("mic session fail attempt=\(attempt) err=\(error.localizedDescription)")
                        if !isCallAttempt {
                            try? self.session.setActive(false, options: .notifyOthersOnDeactivation)
                            if attempt < attempts { Thread.sleep(forTimeInterval: 0.3) }
                        }
                    }
                }
                if activated && !isCallAttempt { Thread.sleep(forTimeInterval: 0.2) }
                DispatchQueue.main.async {
                    guard self.micStartToken == token else { return }
                    self.micStarting = false
                    if isCallAttempt {
                        guard !MicGate.shared.callSuppressed || MicGate.shared.callRecording else { return }
                    }
                    guard activated else {
                        if isCallAttempt {
                            MicGate.shared.callAudioUnavailable("session activation failed")
                        } else {
                            HealthMon.fail(.mic, "Microphone unavailable: session activation failed")
                            Relay.shared.sendJSON(["type": "mic", "on": false, "reason": "microphone unavailable"])
                            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                                guard let self, self.micStartToken == token, !self.engine.isRunning,
                                      !MicGate.shared.callSuppressed else { return }
                                self.setMic(true)
                            }
                        }
                        return
                    }
                    Diag.log("mic step input")
                    let input = self.engine.inputNode
                    if !self.tapInstalled {
                        let fmt = input.outputFormat(forBus: 0)
                        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
                            if isCallAttempt { MicGate.shared.callAudioUnavailable("invalid input format") }
                            else {
                                HealthMon.fail(.mic, "Microphone unavailable: invalid input format")
                                Relay.shared.sendJSON(["type": "mic", "on": false, "reason": "microphone unavailable"])
                            }
                            return
                        }
                        guard fmt.sampleRate == self.session.sampleRate else {
                            if isCallAttempt { MicGate.shared.callAudioUnavailable("format mismatch") }
                            else { HealthMon.fail(.mic, "Microphone format mismatch \(fmt.sampleRate) vs \(self.session.sampleRate)") }
                            return
                        }
                        Clips.shared.prepare(fmt)
                        Relay.shared.prepare(fmt)
                        self.noiseFloor = 0.010; self.calibCount = 0
                        Diag.log("mic step tap")
                        do {
                            input.installTap(onBus: 0, bufferSize: 2048, format: fmt) { [weak self] b, _ in
                                self?.handleBuffer(b)
                            }
                        } catch {
                            self.tapInstalled = false
                            Diag.log("mic tap failed")
                            if isCallAttempt { MicGate.shared.callAudioUnavailable("tap failed") }
                            else { HealthMon.fail(.mic, "Microphone tap failed: \(error.localizedDescription)") }
                            return
                        }
                        self.tapInstalled = true
                    }
                    guard self.engine.inputNode.numberOfInputs > 0 else {
                        if isCallAttempt { MicGate.shared.callAudioUnavailable("no audio input") }
                        else { HealthMon.fail(.mic, "No audio input") }
                        return
                    }
                    Diag.log("mic step start")
                    do { try self.engine.start() } catch {
                        if self.tapInstalled {
                            self.engine.inputNode.removeTap(onBus: 0)
                            self.tapInstalled = false
                        }
                        if isCallAttempt { MicGate.shared.callAudioUnavailable("engine start failed") }
                        else {
                            HealthMon.fail(.mic, "Microphone unavailable: \(error.localizedDescription)")
                            Relay.shared.sendJSON(["type": "mic", "on": false, "reason": "microphone unavailable"])
                        }
                        return
                    }
                    guard self.engine.isRunning else {
                        if self.tapInstalled {
                            self.engine.inputNode.removeTap(onBus: 0)
                            self.tapInstalled = false
                        }
                        if isCallAttempt { MicGate.shared.callAudioUnavailable("engine not running") }
                        else {
                            HealthMon.fail(.mic, "Microphone unavailable")
                            Relay.shared.sendJSON(["type": "mic", "on": false, "reason": "microphone unavailable"])
                        }
                        return
                    }
                    if isCallAttempt { MicGate.shared.callMicStarted() }
                    Relay.shared.sendJSON(["type": "mic", "on": true])
                }
            }
        } else {
            micStartToken += 1
            micStarting = false
            if MicGate.shared.callSuppressed {
                if engine.isRunning { engine.stop() }
                if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
                Clips.shared.flush()
                silence?.stop(); silence = nil
                return
            }
            guard engine.isRunning || tapInstalled else { return }
            engine.stop()
            if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
            Clips.shared.flush()
            if Settings.shared.isOn(.silentKeepAlive) {
                if MicGate.shared.cooldownActiveNow { try? session.setActive(false) }
                startKeepAlive()
            } else {
                silence?.stop(); silence = nil
                try? session.setActive(false)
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
        location.showsBackgroundLocationIndicator = false
        location.pausesLocationUpdatesAutomatically = false
        location.requestAlwaysAuthorization()
        location.startMonitoringSignificantLocationChanges()
        location.startUpdatingLocation()
        Geofences.rearm()
    }

    func locationManager(_ m: CLLocationManager, didUpdateLocations locs: [CLLocation]) {
        guard let l = locs.max(by: { $0.timestamp < $1.timestamp }) else { return }
        let oneShotActive = locationOneShot.active
        let label = locationOneShotLabel
        if l.timestamp <= lastLocationTimestamp {
            if oneShotActive && Date().timeIntervalSince(l.timestamp) < 30 {
                _ = locationOneShot.finish(token: locationOneShot.token)
                restoreLocationCadence()
            }
            return
        }
        if !Settings.shared.isOn(.location) {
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
            return
        }
        lastLocationTimestamp = l.timestamp
        let mph = max(l.speed, 0) * 2.23694
        if mph > 25, Date().timeIntervalSince(lastSpeedAlert) > 120 {
            lastSpeedAlert = Date()
            Relay.shared.sendJSON(["type": "alert", "title": "Driving",
                                   "reason": String(format: "%.0f mph", mph),
                                   "feature": "location", "ok": true, "push": Settings.shared.isOn(.pushAlerts),
                                   "at": l.timestamp.timeIntervalSince1970])
        }
        Outbox.shared.send(["type": "loc", "lat": l.coordinate.latitude, "lon": l.coordinate.longitude,
                            "speed": l.speed, "heading": l.course, "acc": l.horizontalAccuracy,
                            "t": l.timestamp.timeIntervalSince1970])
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
                reason = locationPrecheckReason() ?? "permission not Always"
            } else if ns.code == CLError.network.rawValue {
                reason = "offline"
            } else {
                reason = LocationDiagnostic.timeoutReason(lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                                           background: UIApplication.shared.applicationState != .active,
                                                           offline: !(Sock.shared.isUp || Mqtt.shared.isReady))
            }
            _ = locationOneShot.finish(token: locationOneShot.token)
            restoreLocationCadence()
            reportLocationDiagnostic(reason, label: locationOneShotLabel)
        }
        HealthMon.fail(.location, e.localizedDescription)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if locationOneShot.active, let reason = locationPrecheckReason() {
            _ = locationOneShot.finish(token: locationOneShot.token)
            restoreLocationCadence()
            reportLocationDiagnostic(reason, label: locationOneShotLabel)
        }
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
        let status = location.authorizationStatus
        let authorized = status == .authorizedAlways || status == .authorizedWhenInUse
        guard RefreshCore.shouldRequestFix(locationEnabled: Settings.shared.isOn(.location), authorized: authorized) else {
            reportLocationDiagnostic(locationPrecheckReason() ?? "permission not Always", label: "Refresh")
            return
        }
        beginLocationOneShot(label: "Refresh")
        location.requestLocation()
    }

    func locateNow() {
        if let reason = locationPrecheckReason() {
            reportLocationDiagnostic(reason, label: "Locate")
            return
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
            let offline = !(Sock.shared.isUp || Mqtt.shared.isReady)
            let reason = LocationDiagnostic.timeoutReason(lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                                          background: UIApplication.shared.applicationState != .active,
                                                          offline: offline)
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
        guard Date().timeIntervalSince(l.timestamp) < 60 else { return false }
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
        guard Settings.shared.isOn(.liveCamera) else { return }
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

    func snap() {
        guard Settings.shared.isOn(.camera) else { cameraSnap(false, "camera disabled"); return }
        guard Settings.shared.inWindow() else { cameraSnap(false, "outside schedule"); return }
        let auth = AVCaptureDevice.authorizationStatus(for: .video)
        if auth == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { [weak self] ok in
                DispatchQueue.main.async {
                    if ok { self?.snap() }
                    else {
                        HealthMon.fail(.camera, "Camera permission denied")
                        self?.cameraSnap(false, "camera permission denied")
                    }
                }
            }
            return
        }
        guard auth == .authorized else {
            HealthMon.fail(.camera, "Camera permission denied")
            cameraSnap(false, "camera permission denied")
            return
        }
        guard !snapping else { return }
        configureCamera()
        guard configured else {
            HealthMon.fail(.camera, "Camera unavailable")
            cameraSnap(false, "camera unavailable")
            return
        }
        Diag.log("snap capture")
        snapping = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, self.snapping else { return }
            self.snapping = false
            self.camQ.async { if self.capture.isRunning { self.capture.stopRunning() } }
            Diag.log("snap timeout")
            HealthMon.fail(.camera, "Snap timed out")
            self.cameraSnap(false, "Snap timed out")
        }
        camQ.async {
            if !self.capture.isRunning { self.capture.startRunning() }
            self.camQ.asyncAfter(deadline: .now() + 0.25) {
                guard self.capture.isRunning else {
                    self.snapping = false
                    Diag.log("snap session not running")
                    HealthMon.fail(.camera, "Capture session not running")
                    self.cameraSnap(false, "Capture session not running")
                    return
                }
                Diag.log("snap photo request")
                let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
                self.photoOut.capturePhoto(with: settings, delegate: self)
            }
        }
    }

    func photoOutput(_ o: AVCapturePhotoOutput, didFinishProcessingPhoto p: AVCapturePhoto, error: Error?) {
        snapping = false
        camQ.async { if self.capture.isRunning, !self.videoOn { self.capture.stopRunning() } }
        if let e = error {
            Diag.log("photo error \(e.localizedDescription)")
            HealthMon.fail(.camera, e.localizedDescription)
            cameraSnap(false, e.localizedDescription)
            return
        }
        guard let d = p.fileDataRepresentation() else {
            Diag.log("photo no data")
            HealthMon.fail(.camera, "No JPEG data")
            cameraSnap(false, "No JPEG data")
            return
        }
        guard MediaValidation.isJPEG(d) else {
            Diag.log("photo invalid jpeg bytes=\(d.count)")
            HealthMon.fail(.camera, "Invalid JPEG data")
            cameraSnap(false, "Invalid JPEG data")
            return
        }
        Diag.log("photo ok bytes=\(d.count)")
        Outbox.shared.send(["type": "photo", "b64": d.base64EncodedString(), "t": Date().timeIntervalSince1970])
    }

    private func startWatchdog() {
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard Settings.shared.isOn(.watchdog) else { return }
            guard !MicGate.shared.callSuppressed else {
                HealthMon.sweep()
                return
            }
            if (MicGate.shared.shouldRun && !MicGate.shared.cooldownActiveNow) ||
                (!MicGate.shared.manualStop && MicGate.shared.listening),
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
        case .mic, .voiceActivity: MicGate.shared.apply()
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
        case .callRec:
            MicGate.shared.callRecSettingChanged()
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
