import Foundation
import UIKit
import CoreImage

final class ClipboardService {
    var onText: ((String) -> Void)?
    private var tracker = ClipboardTracker()
    private var timer: Timer?
    private var enabled = false

    func apply(enabled: Bool) {
        self.enabled = enabled
        timer?.invalidate(); timer = nil
        if enabled {
            poll()
            timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.poll() }
        }
    }

    func foreground() {
        guard enabled else { return }
        poll()
    }

    private func poll() {
        guard enabled else { return }
        if let text = tracker.consider(UIPasteboard.general.string) {
            onText?(text)
        }
    }
}

enum ImageCapping {
    static func jpeg(_ image: UIImage) -> Data? {
        let original = image.size
        guard original.width > 0, original.height > 0 else { return nil }
        let longest = max(original.width, original.height)
        var scale = min(1, ImageCapPolicy.maxLongEdge / longest)
        let qualities: [CGFloat] = [0.82, 0.7, 0.6, 0.5, 0.4, 0.3, 0.22, 0.15, 0.1, 0.05]
        for _ in 0..<6 {
            let target = CGSize(width: max(1, (original.width * scale).rounded()),
                                height: max(1, (original.height * scale).rounded()))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: target, format: format)
            let resized = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: target))
            }
            for q in qualities {
                if let data = resized.jpegData(compressionQuality: q), data.count <= ImageCapPolicy.maxJpegBytes {
                    return data
                }
            }
            if max(target.width, target.height) <= 320 { break }
            scale *= 0.72
        }
        return nil
    }
}

enum PairingQR {
    static func image(for text: String) -> UIImage? {
        guard let data = text.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let context = CIContext()
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    static func current(relay: String) -> (text: String, image: UIImage)? {
        let payload = PairingCode.current(relay: relay)
        guard let text = PairingCode.encode(payload), let img = image(for: text) else { return nil }
        return (text, img)
    }
}
