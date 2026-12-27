import Foundation
import AVFoundation

final class SilentKeepAlive {
    private let session = AVAudioSession.sharedInstance()
    private var player: AVAudioPlayer?
    private var active = false

    func update(enabled: Bool, micEngineRunning: Bool) {
        let should = KeepAlivePolicy.shouldPlay(keepAliveEnabled: enabled, micEngineRunning: micEngineRunning)
        if should { start() } else { stop() }
    }

    private func start() {
        if active, player?.isPlaying == true { return }
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            Diag.shared.log("keepalive session failed: \(error.localizedDescription)")
            return
        }
        player = try? AVAudioPlayer(data: WAVCore.silence(seconds: 1))
        player?.volume = 0
        player?.numberOfLoops = -1
        player?.prepareToPlay()
        player?.play()
        active = true
    }

    func stop() {
        active = false
        player?.stop()
        player = nil
    }
}
