import Foundation
import AVFoundation

final class MicService: NSObject {
    var onState: ((MicSnapshot) -> Void)?
    var onPCM: (([Int16]) -> Void)?
    var onClip: ((Data, Double, URL) -> Void)?
    var onAlert: ((String, String, Bool) -> Void)?

    private let q = DispatchQueue(label: "sync2.mic")
    private let audioLock = NSLock()
    private let engine = AVAudioEngine()
    private let session = AVAudioSession.sharedInstance()
    private let downsampler = PCMDownsampler()
    private let clipRecorder = ClipFileRecorder()
    private var observers: [NSObjectProtocol] = []
    private var machine = MicStateMachine(mode: .onDemand)
    private let lock = NSLock()
    private var _snapshot = MicSnapshot(state: .idle, on: false, engine: false, mode: .onDemand)
    private var tapInstalled = false
    private var captureClips = true
    private var disarmToken = 0
    private var disarmWork: DispatchWorkItem?
    private var authStatus: PermissionStatus {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        case .authorized: return .authorized
        @unknown default: return .denied
        }
    }

    var snapshot: MicSnapshot {
        lock.lock(); defer { lock.unlock() }
        return _snapshot
    }

    override init() {
        super.init()
        clipRecorder.onSegment = { [weak self] data, seconds, url in
            Diag.shared.log("clip file ready path=\(url.path) bytes=\(data.count) seconds=\(String(format: "%.2f", seconds))")
            self?.onClip?(data, seconds, url)
        }
        clipRecorder.onError = { [weak self] reason in
            Diag.shared.log("clip capture error: \(reason)")
            self?.onAlert?("Clip capture failed", reason, false)
        }
        registerAudioObservers()
    }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    private func registerAudioObservers() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: nil) { [weak self] n in
            guard let self, let info = n.userInfo,
                  let raw = (info[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            if type == .began {
                self.clipRecorder.handleInterruptionBegan()
            } else if type == .ended {
                let optsRaw = (info[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
                let opts = AVAudioSession.InterruptionOptions(rawValue: optsRaw)
                self.clipRecorder.handleInterruptionEnded(shouldResume: opts.contains(.shouldResume))
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: nil) { [weak self] _ in
            self?.clipRecorder.handleRouteChange()
        })
    }



    func requestIfNeeded() {
        guard PermissionPolicy.shouldRequest(authStatus) else { return }
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
    }

    func apply(enabled: Bool, mode: MicMode, captureClips: Bool) {
        q.async {
            self.captureClips = captureClips
            let previousMode = self.machine.snapshot.mode, switchedToOnDemand = previousMode != mode && mode == .onDemand
            self.machine.setMode(mode)
            self.updateSnapshot(self.machine.snapshot)
            if !enabled {
                self.stopLocked()
            } else if switchedToOnDemand {
                self.stopLocked()
            } else if self.machine.snapshot.state == .idle {
                self.startLocked(seconds: nil)
            }
        }
    }

    func startListening(seconds: Double?) {
        q.async { self.startLocked(seconds: seconds) }
    }

    func stopListening() {
        q.async { self.stopLocked() }
    }

    func updateMode(_ mode: MicMode) {
        q.async { self.machine.setMode(mode); self.updateSnapshot(self.machine.snapshot) }
    }

    private func updateSnapshot(_ s: MicSnapshot) {
        lock.lock(); _snapshot = s; lock.unlock()
        onState?(s)
    }

    private func logSession(_ event: String) {
        Diag.shared.log("mic session \(event) category=\(session.category.rawValue) active=\(AudioSessionTrace.shared.isActive ? 1 : 0)")
    }

    private func emit(_ transition: MicTransition) {
        updateSnapshot(transition.snapshot)
        Diag.shared.log(transition.snapshot.diagLine)
        if let reason = transition.alert {
            Diag.shared.log("mic activation failed: \(reason)")
            onAlert?("Microphone unavailable", reason, false)
        }
    }

    private func startLocked(seconds: Double?) {
        guard machine.snapshot.state == .idle else { return }
        let tr = machine.handle(.listen)
        emit(tr)
        if let s = seconds, s > 0, machine.snapshot.mode != .always {
            disarmToken += 1
            let token = disarmToken
            disarmWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.q.async {
                    guard self.disarmToken == token else { return }
                    self.stopLocked()
                }
            }
            disarmWork = work
            q.asyncAfter(deadline: .now() + s, execute: work)
        }
        beginActivationLocked()
    }

    private func beginActivationLocked() {
        if PermissionPolicy.shouldRequest(authStatus) {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
                guard let self else { return }
                self.q.async {
                    if ok { self.activateLocked() }
                    else { self.activationFailedLocked("microphone permission denied") }
                }
            }
            return
        }
        guard authStatus == .authorized else {
            activationFailedLocked("microphone permission denied")
            return
        }
        activateLocked()
    }

    private func activateLocked() {
        var lastReason = "session activation failed"
        var activated = false
        for attempt in 1...3 {
            do {
                // .mixWithOthers allows clip playback without tearing down recording; calls still take the mic.
                try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
                logSession("set-category-playAndRecord")
                try session.setActive(true)
                AudioSessionTrace.shared.setActive(true)
                logSession("activate")
                activated = true
                break
            } catch {
                lastReason = error.localizedDescription
                logSession("activation-failed")
                Diag.shared.log("mic activation failed attempt=\(attempt) reason=\(lastReason)")
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
                AudioSessionTrace.shared.setActive(false)
                logSession("deactivate-after-failure")
                if attempt < 3 { Thread.sleep(forTimeInterval: 0.3) }
            }
        }
        guard activated else {
            activationFailedLocked(lastReason)
            return
        }
        startEngineLocked()
    }

    private func startEngineLocked() {
        engine.stop()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.reset()
        var input = engine.inputNode
        var fmt = input.inputFormat(forBus: 0)
        for attempt in 1...3 {
            if MicInputFormatValidator.isValid(sampleRate: fmt.sampleRate, channels: Int(fmt.channelCount)) {
                break
            }
            if attempt < 3 {
                Thread.sleep(forTimeInterval: 0.3)
                engine.reset()
                input = engine.inputNode
                fmt = input.inputFormat(forBus: 0)
            }
        }
        guard MicInputFormatValidator.isValid(sampleRate: fmt.sampleRate, channels: Int(fmt.channelCount)) else {
            let route = session.currentRoute.inputs.first?.portType.rawValue ?? "none"
            Diag.shared.log("mic invalid input format sampleRate=\(fmt.sampleRate) channels=\(fmt.channelCount) category=\(session.category.rawValue) route=\(route)")
            activationFailedLocked("invalid input format")
            return
        }
        audioLock.lock()
        downsampler.reset(sampleRate: fmt.sampleRate)
        audioLock.unlock()
        engine.prepare()
        input.installTap(onBus: 0, bufferSize: 2048, format: fmt) { [weak self] buffer, _ in
            self?.handleBuffer(buffer)
        }
        tapInstalled = true
        do {
            try engine.start()
        } catch {
            if tapInstalled {
                input.removeTap(onBus: 0)
                tapInstalled = false
            }
            engine.reset()
            activationFailedLocked("engine start failed: \(error.localizedDescription)")
            return
        }
        if captureClips { clipRecorder.start() }
        let tr = machine.handle(.activated)
        emit(tr)
    }

    private func activationFailedLocked() {
        activationFailedLocked("session activation failed")
    }

    private func activationFailedLocked(_ reason: String) {
        teardownEngineLocked()
        let tr = machine.handle(.activationFailed(reason: reason))
        emit(tr)
    }

    private func stopLocked() {
        disarmToken += 1
        disarmWork?.cancel(); disarmWork = nil
        let before = machine.snapshot
        if before.state != .idle {
            _ = machine.handle(.stop)
            emit(MicTransition(snapshot: machine.snapshot, alert: nil))
        } else {
            Diag.shared.log(before.diagLine)
        }
        clipRecorder.stop()
        teardownEngineLocked()
        let stopped = machine.handle(.stopped)
        emit(stopped)
    }

    private func teardownEngineLocked() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning { engine.stop() }
        engine.reset()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        AudioSessionTrace.shared.setActive(false)
        logSession("deactivate")
    }

    private func handleBuffer(_ buffer: AVAudioPCMBuffer) {
        guard snapshot.engine else { return }
        audioLock.lock()
        let samples = downsampler.process(buffer)
        audioLock.unlock()
        guard !samples.isEmpty else { return }
        onPCM?(samples)
    }
}
