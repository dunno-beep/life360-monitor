import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

enum HeicCap {
    static let maxLongEdge = 1600
    static let maxJpegBytes = 200 * 1024

    static func isHEIC(_ data: Data) -> Bool {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(src) as String? else { return false }
        let lower = type.lowercased()
        if lower.contains("heic") || lower.contains("heif") { return true }
        if let ut = UTType(type) { return ut.conforms(to: .heic) || ut.conforms(to: .heif) }
        return false
    }

    static func isJPEG(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let b = [UInt8](data.prefix(2))
        let e = [UInt8](data.suffix(2))
        return b[0] == 0xFF && b[1] == 0xD8 && e[0] == 0xFF && e[1] == 0xD9
    }

    static func dimensions(_ data: Data) -> (width: Int, height: Int)? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? NSNumber,
              let h = props[kCGImagePropertyPixelHeight] as? NSNumber else { return nil }
        return (w.intValue, h.intValue)
    }

    /// Real HEIC decode -> one JPEG re-encode path with edge/byte caps. Never
    /// passthrough: input must be HEIC and output must be a valid JPEG.
    static func cappedJpeg(from heicData: Data) -> Data? {
        guard isHEIC(heicData),
              let src = CGImageSourceCreateWithData(heicData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let origW = image.width
        let origH = image.height
        guard origW > 0, origH > 0 else { return nil }
        var scale = min(1.0, Double(maxLongEdge) / Double(max(origW, origH)))
        let qualities: [Double] = [0.85, 0.7, 0.55, 0.4, 0.3, 0.2, 0.12, 0.07]
        for _ in 0..<5 {
            let w = max(1, Int((Double(origW) * scale).rounded()))
            let h = max(1, Int((Double(origH) * scale).rounded()))
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let scaled = ctx.makeImage() else { return nil }
            for q in qualities {
                let out = NSMutableData()
                guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { continue }
                let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: q]
                CGImageDestinationAddImage(dest, scaled, props as CFDictionary)
                guard CGImageDestinationFinalize(dest) else { continue }
                let data = out as Data
                if data.count <= maxJpegBytes && isJPEG(data) && !isHEIC(data) {
                    if let dim = dimensions(data), max(dim.width, dim.height) <= maxLongEdge {
                        return data
                    }
                }
            }
            scale *= 0.72
        }
        return nil
    }
}
