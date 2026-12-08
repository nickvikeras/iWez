import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins

/// QR codes for the `authorized_keys` line (§6.3), via CoreImage's `CIQRCodeGenerator`.
enum QRCode {
    /// A black-on-white QR code with `modulePixels` pixels per module, or nil on failure.
    static func image(for text: String, modulePixels: CGFloat = 8) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: modulePixels, y: modulePixels))
        return CIContext().createCGImage(scaled, from: scaled.extent)
    }
}
