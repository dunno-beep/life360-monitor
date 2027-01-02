import Foundation
import AVFoundation

final class SilentKeepAlive {
    private let session = AVAudioSession.sharedInstance()
    private var player: AVAudioPlayer?
    private var active = false
    private var micState: MicState = .idle
    private var micNeedsSession = false

    func update(enabled: Bool, micState: MicState, micEngineRunning: Bool) {
        self.micState = micState
        self.micNeedsSession = KeepAlivePolicy.micNeedsSession(engine: micEngineRunning, state: micState)
        let should = KeepAlivePolicy.shouldPlay(keepAliveEnabled: enabled,
                                                micState: micState,
                                                micEngineRunning: micEngineRunning)
        if should { start() } else { stop() }
    }

    private func logSession(_ event: String) {
        Diag.shared.log("keepalive session \(event) category=\(session.category.rawValue) active=\(AudioSessionTrace.shared.isActive ? 1 : 0)")
    }

    private func start() {
        guard micState == .idle, !micNeedsSession else {
            logSession("skip-start-mic-not-idle")
            return
        }
        if active, player?.isPlaying == true { return }
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            logSession("set-category-playback")
            try session.setActive(true)
            AudioSessionTrace.shared.setActive(true)
            logSession("activate")
        } catch {
            logSession("session-failed")
            Diag.shared.log("keepalive session failed: \(error.localizedDescription)")
            return
        }
        player = try? AVAudioPlayer(data: WAVCore.silence(seconds: 1))
        player?.volume = 0
        player?.numberOfLoops = -1
        player?.prepareToPlay()
        player?.play()
        active = true
        logSession("started")
    }

    func stop() {
        let wasActive = active
        active = false
        player?.stop()
        player = nil
        if micNeedsSession {
            logSession("stop-mic-needs-session")
            return
        }
        guard micState == .idle else {
            logSession("stop-mic-not-idle")
            return
        }
        guard wasActive || AudioSessionTrace.shared.isActive else { return }
        do {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
            AudioSessionTrace.shared.setActive(false)
            logSession("deactivate")
        } catch {
            logSession("deactivate-failed")
            Diag.shared.log("keepalive session deactivate failed: \(error.localizedDescription)")
        }
    }
}
