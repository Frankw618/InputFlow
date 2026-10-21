import AppKit

extension NSImage {
    func markTemplateIfGrayScaleOrPdf(url: URL? = nil) -> NSImage {
        let image = copy() as! NSImage

        if url?.pathExtension == "pdf" || isGrayScale() {
            image.isTemplate = true
        }

        return image
    }

    func isGrayScale() -> Bool {
        guard let imageRef = cgImage(),
              let colorSpace = imageRef.colorSpace
        else { return false }

        if colorSpace.model == .monochrome {
            return true
        }

        let width = imageRef.width
        let height = imageRef.height
        guard width > 0, height > 0, width <= 2048, height <= 2048 else { return false }
        // Source icons may be RGB24, padded, indexed, or use a different alpha
        // layout. Normalize before reading pixels instead of assuming RGBA32.
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        return pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(
                data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(imageRef, in: CGRect(x: 0, y: 0, width: width, height: height))
            for offset in stride(from: 0, to: bytes.count, by: 4) {
                if bytes[offset] != bytes[offset + 1] || bytes[offset + 1] != bytes[offset + 2] {
                    return false
                }
            }
            return true
        }
    }

    func cgImage() -> CGImage? {
        var rect = CGRect(origin: .zero, size: size)
        return cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }
}
