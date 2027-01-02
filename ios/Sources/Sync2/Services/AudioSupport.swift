import Foundation
import AVFoundation

final class AudioSessionTrace {
    static let shared = AudioSessionTrace()
    private let lock = NSLock()
    private var active = false

    var isActive: Bool {
        lock.lock(); defer { lock.unlock() }
        return active
    }

    func setActive(_ value: Bool) {
        lock.lock(); active = value; lock.unlock()
    }
}

final class PCMDownsampler {
    let targetRate = 16_000.0
    private var srcRate = 0.0
    private var nextPos = 0.0
    private var baseIndex = 0.0
    private var previous: Float = 0
    private var hasPrevious = false

    func reset(sampleRate: Double) {
        srcRate = sampleRate
        nextPos = 0
        baseIndex = 0
        previous = 0
        hasPrevious = false
    }

    func process(_ buf: AVAudioPCMBuffer) -> [Int16] {
        let sr = buf.format.sampleRate
        let n = Int(buf.frameLength)
        let channels = Int(buf.format.channelCount)
        guard sr > 0, n > 1, channels > 0, let chans = buf.floatChannelData else { return [] }
        if abs(sr - srcRate) > 0.5 { reset(sampleRate: sr) }
        func sample(_ i: Int) -> Float {
            var sum: Float = 0
            for c in 0..<channels { sum += chans[c][i] }
            return sum / Float(channels)
        }
        let ratio = sr / targetRate
        let capacity = Int(Double(n) / ratio) + 8
        var out: [Int16] = []
        out.reserveCapacity(capacity)
        if !hasPrevious { previous = sample(0); hasPrevious = true }
        let start = baseIndex
        let end = start + Double(n - 1)
        while nextPos < end && out.count < capacity {
            let v: Float
            if nextPos < start {
                let t = Float(nextPos - (start - 1))
                v = previous + (sample(0) - previous) * max(0, min(1, t))
            } else {
                let rel = nextPos - start
                let i = Int(rel)
                let frac = Float(rel - Double(i))
                let a = sample(i)
                let b = sample(i + 1)
                v = a + (b - a) * frac
            }
            let clamped = max(-1, min(1, v))
            out.append(Int16(clamped * 32767))
            nextPos += ratio
        }
        previous = sample(n - 1)
        baseIndex += Double(n)
        return out
    }
}

final class ClipRecorder {
    static let sampleRate = WAVCore.captureSampleRate
    static let maxSamples = WAVCore.maxClipSamples
    private var samples: [Int16] = []
    private(set) var recording = false
    private var peak: Int16 = 0

    func begin() {
        samples.removeAll(keepingCapacity: true)
        peak = 0
        recording = true
    }

    func append(_ chunk: [Int16]) {
        guard recording else { return }
        for s in chunk {
            if samples.count >= Self.maxSamples { break }
            samples.append(s)
            let mag = s == Int16.min ? Int16.max : abs(s)
            if mag > peak { peak = mag }
        }
        if samples.count >= Self.maxSamples { recording = false }
    }

    func finish() -> (data: Data, seconds: Double, peak: Int)? {
        guard recording || !samples.isEmpty else { return nil }
        recording = false
        let count = samples.count
        let p = Int(peak)
        let copy = samples
        samples.removeAll(keepingCapacity: false)
        peak = 0
        guard count >= 4_000 else { return nil }
        let data = WAVCore.encodePCM16Mono(copy, sampleRate: Self.sampleRate)
        return (data, Double(count) / Double(Self.sampleRate), p)
    }

    func cancel() {
        samples.removeAll(keepingCapacity: false)
        recording = false
        peak = 0
    }
}
