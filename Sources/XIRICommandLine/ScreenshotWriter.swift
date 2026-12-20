// ScreenshotWriter.swift — saves the Entry graphics frame buffer as a PNG.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XIRI

enum ScreenshotWriter {
    static func makeImage(_ graphics: LightEntryGraphics) -> CGImage? {
        var pixels = graphics.renderTrueColorPixels()
        let width = LightEntryGraphics.screenWidth, height = LightEntryGraphics.screenHeight
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        return pixels.withUnsafeMutableBytes { buffer -> CGImage? in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo.rawValue) else { return nil }
            return context.makeImage()
        }
    }

    static func writePortableNetworkGraphic(_ graphics: LightEntryGraphics, to path: String) -> Bool {
        guard let image = makeImage(graphics),
              let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }
}
