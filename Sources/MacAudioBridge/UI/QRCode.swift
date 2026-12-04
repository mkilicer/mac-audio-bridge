import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// QR code rendered locally with Core Image (no network, no library).
struct QRCodeView: View {
    let text: String
    var size: CGFloat = 132

    var body: some View {
        if let img = QRCache.shared.image(for: text) {
            Image(nsImage: img)
                .interpolation(.none)
                .resizable()
                .frame(width: size, height: size)
                .accessibilityLabel("Bağlantı için QR kod")
        } else {
            Color.secondary.opacity(0.2).frame(width: size, height: size)
        }
    }
}

@MainActor
final class QRCache {
    static let shared = QRCache()
    private var key = ""
    private var cached: NSImage?
    private let context = CIContext()

    func image(for text: String) -> NSImage? {
        if text == key, let cached { return cached }
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = context.createCGImage(out, from: out.extent) else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: out.extent.width, height: out.extent.height))
        key = text
        cached = img
        return img
    }
}
