import CoreImage.CIFilterBuiltins
import SwiftUI

/// QR code for the guide link (30 Nov): visitors on site scan it from the iPad screen, or it is sent as a picture.
enum QR {
    /// Sharp black-on-white QR with a white quiet zone; nil for an empty string.
    static func image(_ text: String, scale: CGFloat = 12) -> UIImage? {
        guard !text.isEmpty else { return nil }
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        guard let ci = f.outputImage?.transformed(by: CGAffineTransform(scaleX: scale, y: scale)),
              let cg = CIContext().createCGImage(ci, from: ci.extent) else { return nil }
        // quiet zone so phones read it from a screen or a print
        let pad = scale * 4, size = CGSize(width: ci.extent.width + 2 * pad, height: ci.extent.height + 2 * pad)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            UIColor.white.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
            UIImage(cgImage: cg).draw(in: CGRect(x: pad, y: pad, width: ci.extent.width, height: ci.extent.height))
        }
    }
}

/// The QR as a shareable picture (Send QR).
struct QRPicture: Transferable {
    let img: UIImage
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { $0.img.pngData() ?? Data() }
    }
}
