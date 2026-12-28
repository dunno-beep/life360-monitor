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

    static func isValidCappedJpeg(_ data: Data) -> Bool {
        guard isJPEG(data), !isHEIC(data), data.count <= maxJpegBytes else { return false }
        guard let dim = dimensions(data), max(dim.width, dim.height) <= maxLongEdge else { return false }
        return true
    }

    private static func thumbnail(from src: CGImageSource, maxPixel: Int) -> CGImage? {
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: false,
            kCGImageSourceShouldCacheImmediately: true
        ]
        if let thumb = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
            return thumb
        }
        // Fallback: decode the full source image and scale it; never passthrough source bytes.
        guard let full = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let longest = max(full.width, full.height)
        let scale = min(1.0, Double(maxPixel) / Double(max(longest, 1)))
        let w = max(1, Int((Double(full.width) * scale).rounded()))
        let h = max(1, Int((Double(full.height) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(full, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double, sourceProps: [CFString: Any]) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if let exif = sourceProps[kCGImagePropertyExifDictionary] { props[kCGImagePropertyExifDictionary] = exif }
        if let gps = sourceProps[kCGImagePropertyGPSDictionary] { props[kCGImagePropertyGPSDictionary] = gps }
        if let orientation = sourceProps[kCGImagePropertyOrientation] { props[kCGImagePropertyOrientation] = orientation }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// Decode HEIC via ImageIO thumbnail (or full-image fallback), re-encode JPEG
    /// with quality stepping 0.8 -> 0.6 floor, downscaling further at the floor if
    /// needed. Never returns original bytes. Preserves EXIF orientation and GPS.
    static func cappedJpeg(from heicData: Data) -> Data? {
        guard isHEIC(heicData),
              let src = CGImageSourceCreateWithData(heicData as CFData, nil) else { return nil }
        let sourceProps = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        let qualities: [Double] = [0.8, 0.75, 0.7, 0.65, 0.6]
        var maxPixel = maxLongEdge
        for _ in 0..<6 {
            guard let img = thumbnail(from: src, maxPixel: maxPixel) else { return nil }
            if max(img.width, img.height) <= maxLongEdge {
                for q in qualities {
                    if let data = encodeJPEG(img, quality: q, sourceProps: sourceProps),
                       isValidCappedJpeg(data) {
                        return data
                    }
                }
            }
            maxPixel = max(320, Int(Double(maxPixel) * 0.75))
        }
        return nil
    }
}
