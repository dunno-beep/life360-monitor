import Foundation
import AVFoundation
import AudioToolbox

/// Segmenting AVAudioRecorder file capture: 16 kHz mono 16-bit PCM WAV files in
/// the app container. Segments at 60 s, on interruptions, and on route changes.
final class ClipFileRecorder {
    var onSegment: ((Data, Double, URL) -> Void)?
    var onError: ((String) -> Void)?

    private let queue = DispatchQueue(label: "sync2.clipfile")
    private let dir: URL
    private var recorder: AVAudioRecorder?
    private var currentURL: URL?
    private var timer: DispatchSourceTimer?
    private var segmentIndex = 0
    private var active = false
    private var interrupted = false

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        dir = docs.appendingPathComponent("clips", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private var settings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: WAVCore.captureSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
    }

    func start() { queue.async { self.startLocked() } }
    func stop() { queue.async { self.stopLocked() } }

    private func startLocked() {
        guard !active else { return }
        let name = "clip-\(Int(Date().timeIntervalSince1970))-\(segmentIndex)-\(String(UUID().uuidString.prefix(4)).lowercased()).wav"
        segmentIndex += 1
        let url = dir.appendingPathComponent(name)
        do {
            let rec = try AVAudioRecorder(url: url, settings: settings)
            rec.isMeteringEnabled = true
            rec.prepareToRecord()
            guard rec.record() else {
                onError?("AVAudioRecorder.record failed path=\(url.path)")
                try? FileManager.default.removeItem(at: url)
                return
            }
            recorder = rec
            currentURL = url
            active = true
            interrupted = false
            scheduleSegmentTimerLocked()
            Diag.shared.log("clip recorder started path=\(url.path)")
        } catch {
            onError?("AVAudioRecorder start failed: \(error.localizedDescription)")
        }
    }

    private func scheduleSegmentTimerLocked() {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + Double(WAVCore.maxClipSeconds))
        t.setEventHandler { [weak self] in self?.finalizeAndRestartLocked() }
        t.resume()
        timer = t
    }

    private func finalizeAndRestartLocked() {
        guard active else { return }
        finalizeLocked()
        active = false
        recorder = nil
        currentURL = nil
        startLocked()
    }

    private func stopLocked() {
        timer?.cancel(); timer = nil
        guard active else { recorder = nil; currentURL = nil; return }
        active = false
        interrupted = false
        finalizeLocked()
        recorder = nil
        currentURL = nil
    }

    private func finalizeLocked() {
        timer?.cancel(); timer = nil
        guard let url = currentURL, let rec = recorder else { return }
        let duration = rec.currentTime
        rec.stop()
        recorder = nil
        currentURL = nil
        guard let data = try? Data(contentsOf: url) else {
            try? FileManager.default.removeItem(at: url)
            onError?("clip segment unreadable path=\(url.path)")
            Diag.shared.log("clip segment rejected unreadable path=\(url.path)")
            return
        }
        guard WAVCore.isValidWAV(data) else {
            try? FileManager.default.removeItem(at: url)
            onError?("clip segment failed isWAV validation; deleted path=\(url.path)")
            Diag.shared.log("clip segment rejected isWAV path=\(url.path) bytes=\(data.count)")
            return
        }
        let seconds = WAVCore.durationSeconds(data) ?? duration
        Diag.shared.log("clip segment valid path=\(url.path) bytes=\(data.count) seconds=\(String(format: "%.2f", seconds))")
        onSegment?(data, seconds, url)
    }

    func handleInterruptionBegan() {
        queue.async {
            guard self.active else { return }
            self.timer?.cancel(); self.timer = nil
            self.interrupted = true
            self.active = false
            self.finalizeLocked()
            self.recorder = nil
            self.currentURL = nil
        }
    }

    func handleInterruptionEnded(shouldResume: Bool) {
        queue.async {
            guard self.interrupted else { return }
            self.interrupted = false
            if shouldResume { self.startLocked() }
        }
    }

    func handleRouteChange() {
        queue.async {
            guard !self.interrupted, self.active else { return }
            self.finalizeLocked()
            self.active = false
            self.recorder = nil
            self.currentURL = nil
            self.startLocked()
        }
    }
}
