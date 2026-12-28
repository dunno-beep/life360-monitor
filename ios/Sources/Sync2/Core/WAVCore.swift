import Foundation
import CoreGraphics

enum ImageCapPolicy {
    static let maxLongEdge: CGFloat = 1600
    static let maxJpegBytes = 200 * 1024
}

enum WAVCore {
    static let captureSampleRate = 16_000
    static let maxClipSeconds = 60
    static let maxClipSamples = captureSampleRate * maxClipSeconds

    static func encodePCM16Mono(_ samples: [Int16], sampleRate: Int = 16_000) -> Data {
        let dataBytes = samples.count * 2
        var out = Data()
        func ascii(_ s: String) { out.append(contentsOf: Array(s.utf8)) }
        func u32(_ v: Int) {
            var x = UInt32(v).littleEndian
            withUnsafeBytes(of: &x) { out.append(contentsOf: $0) }
        }
        func u16(_ v: Int) {
            var x = UInt16(v).littleEndian
            withUnsafeBytes(of: &x) { out.append(contentsOf: $0) }
        }
        ascii("RIFF"); u32(36 + dataBytes); ascii("WAVE")
        ascii("fmt "); u32(16); u16(1); u16(1); u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        ascii("data"); u32(dataBytes)
        for s in samples {
            var x = s.littleEndian
            withUnsafeBytes(of: &x) { out.append(contentsOf: $0) }
        }
        return out
    }

    static func silence(seconds: Double = 1.0, sampleRate: Int = 8_000) -> Data {
        let n = max(1, Int(seconds * Double(sampleRate)))
        return encodePCM16Mono([Int16](repeating: 0, count: n), sampleRate: sampleRate)
    }

    /// Strict WAV validator for recorder output: PCM, 16 kHz, mono, 16-bit,
    /// non-empty data chunk, complete file length.
    static func isValidWAV(_ data: Data) -> Bool {
        guard data.count >= 44 else { return false }
        let b = [UInt8](data)
        func ascii(_ o: Int, _ n: Int) -> String { String(bytes: b[o..<(o + n)], encoding: .ascii) ?? "" }
        func u16(_ o: Int) -> Int { Int(b[o]) | (Int(b[o + 1]) << 8) }
        func u32(_ o: Int) -> Int { Int(b[o]) | (Int(b[o + 1]) << 8) | (Int(b[o + 2]) << 16) | (Int(b[o + 3]) << 24) }
        guard ascii(0, 4) == "RIFF", ascii(8, 4) == "WAVE" else { return false }
        var off = 12
        var fmtOK = false
        var dataLen = 0
        while off + 8 <= b.count {
            let id = ascii(off, 4)
            let len = u32(off + 4)
            let body = off + 8
            guard len >= 0, body + len <= b.count else { return false }
            if id == "fmt " {
                guard len >= 16 else { return false }
                let format = u16(body)
                let channels = u16(body + 2)
                let rate = u32(body + 4)
                let bits = u16(body + 14)
                guard format == 1, channels == 1, rate == captureSampleRate, bits == 16 else { return false }
                fmtOK = true
            } else if id == "data" {
                dataLen = len
            }
            off = body + len + (len & 1)
        }
        return fmtOK && dataLen > 0
    }

    static func isValidWAVFile(_ url: URL) -> Bool {
        guard let d = try? Data(contentsOf: url) else { return false }
        return isValidWAV(d)
    }

    static func durationSeconds(_ data: Data) -> Double? {
        guard data.count >= 44 else { return nil }
        let b = [UInt8](data)
        func u32(_ o: Int) -> Int { Int(b[o]) | (Int(b[o + 1]) << 8) | (Int(b[o + 2]) << 16) | (Int(b[o + 3]) << 24) }
        var off = 12
        while off + 8 <= b.count {
            let id = String(bytes: b[off..<(off + 4)], encoding: .ascii) ?? ""
            let len = u32(off + 4)
            let body = off + 8
            guard len >= 0, body + len <= b.count else { return nil }
            if id == "data" { return Double(len) / Double(captureSampleRate * 2) }
            off = body + len + (len & 1)
        }
        return nil
    }
}

enum LowPowerPolicy {
    static func adjusted(interval: TimeInterval, lowPower: Bool) -> TimeInterval {
        max(1, lowPower ? interval * 2 : interval)
    }
}

enum GeofencePolicy {
    static func entered(distance: Double, radius: Double) -> Bool { distance <= radius }
    static func exited(distance: Double, radius: Double, hysteresis: Double = 30) -> Bool { distance > radius + hysteresis }
}

struct RelayWatchdogState {
    static let interval: TimeInterval = 30
    static let failureAlertAfter = 2
}
