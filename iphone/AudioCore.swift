import AVFoundation

/// Streaming mono 16 kHz resampler used by live PCM and clip capture.
/// Keeps interpolation state across tap buffers; every input buffer yields output.
final class Downsampler {
    let targetRate = 16_000.0
    let target: AVAudioFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                              sampleRate: 16_000, channels: 1, interleaved: false)!

    private var srcRate: Double = 0
    private var nextPos: Double = 0
    private var baseIndex: Double = 0
    private var previous: Float = 0
    private var hasPrevious = false

    func prepare(_ src: AVAudioFormat) {
        srcRate = src.sampleRate
        nextPos = 0
        baseIndex = 0
        previous = 0
        hasPrevious = false
    }

    func process(_ buf: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let sr = buf.format.sampleRate
        let n = Int(buf.frameLength)
        let channels = Int(buf.format.channelCount)
        guard sr > 0, n > 1, channels > 0, let chans = buf.floatChannelData else { return nil }
        if abs(sr - srcRate) > 0.5 {
            srcRate = sr
            nextPos = 0
            baseIndex = 0
            previous = 0
            hasPrevious = false
        }

        func sample(_ i: Int) -> Float {
            var sum: Float = 0
            for c in 0..<channels { sum += chans[c][i] }
            return sum / Float(channels)
        }

        let ratio = sr / targetRate
        let cap = AVAudioFrameCount(Double(n) / ratio + 16)
        guard cap > 0,
              let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: cap),
              let dst = out.floatChannelData?[0] else { return nil }

        if !hasPrevious {
            previous = sample(0)
            hasPrevious = true
        }
        let start = baseIndex
        let end = start + Double(n - 1)
        var outN = 0
        while nextPos < end && outN < Int(cap) {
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
            dst[outN] = v
            outN += 1
            nextPos += ratio
        }
        previous = sample(n - 1)
        baseIndex += Double(n)
        guard outN > 0 else { return nil }
        out.frameLength = AVAudioFrameCount(outN)
        return out
    }
}
