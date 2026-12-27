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
