// Standalone, headless host-image regression. After swift build -c release:
// swiftc -O -I .build/release Tests/HostScreenshot/main.swift \
//   Sources/XIRICommandLine/ScreenshotWriter.swift .build/release/libXIRI.a -o /tmp/xiri-host-screenshot
import CoreGraphics
import Foundation
import ImageIO
import XIRI

var failures = 0
func check(_ condition: Bool, _ label: String) {
    print("\(condition ? "PASS" : "FAIL"): \(label)")
    if !condition { failures += 1 }
}

let graphics = LightEntryGraphics()
let width = LightEntryGraphics.screenWidth
let height = LightEntryGraphics.screenHeight
func write(_ register: UInt32, _ value: UInt32) {
    check(graphics.writeRegister(offset: 0x003f_0000 + register, byteCount: 4, value: UInt64(value)),
          "MMIO \(String(register, radix: 16))")
}
func port(_ function: UInt32, _ value: UInt32) {
    write(0x47ec, function)
    write(0x4fe8, value)
}
func fill(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ index: UInt32) {
    write(0x0c, UInt32(x0)); write(0x1c, UInt32(y0))
    write(0x84, UInt32(x1)); write(0x88, UInt32(y1))
    write(0x38, index)
    write(0x800, 0x3000_0309)
}

// Normalize both generated and decoded images into the same explicit pixel format.
func pixels(_ image: CGImage) -> [UInt32]? {
    guard image.width == width, image.height == height else { return nil }
    var result = [UInt32](repeating: 0, count: width * height)
    let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    let succeeded = result.withUnsafeMutableBytes { bytes -> Bool in
        guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info) else { return false }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    return succeeded ? result : nil
}

func run() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("xiri-host-screenshot-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("frame.png").path
    let colors: [UInt32] = [0x123456, 0xe1296b, 0x37c48a, 0x8952df, 0xf0ab17, 0x2468ac]
    port(0, 0)
    for color in colors {
        for shift: UInt32 in [16, 8, 0] { port(1, (color >> shift) & 0xff) }
    }
    fill(0, 0, width - 1, height - 1, 0)
    var expected = [UInt32](repeating: 0xff12_3456, count: width * height)
    let locations = [(0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1), (137, 291)]
    for (offset, location) in locations.enumerated() {
        let (x, y) = location
        fill(x, y, x, y, UInt32(offset + 1))
        expected[y * width + x] = 0xff00_0000 | colors[offset + 1]
    }
    guard let retained = ScreenshotWriter.makeImage(graphics) else {
        check(false, "create host image")
        return
    }
    check(pixels(retained) == expected, "host image dimensions, RGB channels and asymmetric row/column placement")
    check(ScreenshotWriter.writePortableNetworkGraphic(graphics, to: path), "write PNG")
    guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        check(false, "decode saved PNG")
        return
    }
    check(CGImageSourceGetCount(source) == 1, "PNG contains one image")
    check(pixels(decoded) == expected, "PNG round-trip preserves every pixel")

    fill(0, 0, width - 1, height - 1, 2)
    port(0, 2)
    for component: UInt32 in [0x65, 0x43, 0x21] { port(1, component) }
    check(pixels(retained) == expected, "retained host image survives framebuffer and palette mutation")
    check(pixels(decoded) == expected, "decoded PNG remains independent of emulator state")
    guard let changed = ScreenshotWriter.makeImage(graphics) else {
        check(false, "create updated host image")
        return
    }
    check(pixels(changed) == [UInt32](repeating: 0xff65_4321, count: width * height), "new host image reflects drawing and palette updates")
    write(0x47ec, 6); write(0x4ff0, 0)
    guard let blanked = ScreenshotWriter.makeImage(graphics) else {
        check(false, "create blanked host image")
        return
    }
    check(pixels(blanked) == [UInt32](repeating: 0xff00_0000, count: width * height), "video blanking reaches host image")
    check(!ScreenshotWriter.writePortableNetworkGraphic(graphics, to: directory.appendingPathComponent("missing/frame.png").path),
          "unwritable destination reports failure")
}
do { try run() } catch { check(false, "\(error)") }
exit(failures == 0 ? 0 : 1)
