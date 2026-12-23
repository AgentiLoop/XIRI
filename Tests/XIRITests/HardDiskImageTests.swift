import XCTest
@testable import XIRI

final class HardDiskImageTests: XCTestCase {
    private func word(_ block: [UInt8], _ offset: Int) -> UInt32 { block[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) } }

    /// The words IRIX 5.3's fx wrote on a disk of 2 GB, but for its own file sgilabel.
    func testHeaderIsWhatFxWrites() {
        let block = HardDiskImage.volumeHeader(blockCount: 4_194_304)
        let expected: [Int: UInt32] = [
            0x00: 0x0be5a941, 0x04: 0x00000001, 0x08: 0x2f756e69, 0x0c: 0x78000000, 0x1c: 0x10410000, 0x20: 0x00100000, 0x24: 0x0000003f,
            0x28: 0x02000001, 0x2c: 0x34, 0x34: 8, 0x138: 0x003eb140, 0x13c: 0xfc0, 0x140: 7, 0x144: 0x00013ef0, 0x148: 0x003ec100, 0x14c: 3,
            0x198: 0xfc0, 0x1b0: 0x003ffff0, 0x1b8: 6]
        for offset in stride(from: 0, to: 512, by: 4) where offset != 0x1f8 {
            XCTAssertEqual(word(block, offset), expected[offset] ?? 0, String(format: "at %x", offset))
        }
        XCTAssertEqual(stride(from: 0, to: 512, by: 4).reduce(UInt32(0)) { $0 &+ word(block, $1) }, 0)
    }

    func testNewImageHasItsSizeAndNeverReplacesAFile() throws {
        let path = NSTemporaryDirectory() + "xiri-disk-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: path) }
        try HardDiskImage.create(path: path, megabytes: 1024)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path)[.size] as? Int, 1 << 30)
        XCTAssertTrue(HardDiskImage.hasVolumeHeader(path: path))
        XCTAssertThrowsError(try HardDiskImage.create(path: path, megabytes: 1))
        XCTAssertFalse(HardDiskImage.hasVolumeHeader(path: "/dev/null"))
    }
}
