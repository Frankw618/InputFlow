import AppKit
import XCTest
@testable import Input_Source_Pro

final class InputSourceIconTests: XCTestCase {
    @MainActor
    func testPersonalSourceIconsAreBundledAndValid() throws {
        for source in ["com.apple.keylayout.US", "com.apple.inputmethod.SCIM.ITABC"] {
            let image = try XCTUnwrap(InputSource.bundledIcon(for: source))
            XCTAssertTrue(image.isValid)
            XCTAssertGreaterThan(image.size.width, 0)
        }
        XCTAssertNil(InputSource.bundledIcon(for: "com.example.other"))
    }

    func testGrayscaleRGB24WithRowPaddingIsRecognized() throws {
        let image = try makeImage(bytes: [80, 80, 80, 200, 200, 200, 0, 255])
        XCTAssertTrue(image.isGrayScale())
    }

    func testColorRGB24IsNotMarkedAsTemplate() throws {
        let image = try makeImage(bytes: [255, 0, 0, 0, 0, 255, 80, 80])
        XCTAssertFalse(image.isGrayScale())
        XCTAssertFalse(image.markTemplateIfGrayScaleOrPdf().isTemplate)
    }

    private func makeImage(bytes: [UInt8]) throws -> NSImage {
        let data = Data(bytes) as CFData
        let provider = try XCTUnwrap(CGDataProvider(data: data))
        let cgImage = try XCTUnwrap(CGImage(
            width: 2, height: 1, bitsPerComponent: 8, bitsPerPixel: 24,
            bytesPerRow: 8, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
        return NSImage(cgImage: cgImage, size: NSSize(width: 2, height: 1))
    }
}
