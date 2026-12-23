import AVFoundation
import XCTest
@testable import XIRI

/// Audio CDs from CUE sheets and folders of songs, and the drive that plays them.
final class AudioCompactDiscTests: XCTestCase {
    var folder = ""

    override func setUpWithError() throws {
        folder = NSTemporaryDirectory() + "xiri-audio-cd-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(atPath: folder) }

    /// Every sector tells its number apart, so that mistakes of place show.
    func sectors(_ range: Range<Int>, length: Int = 2352) -> [UInt8] {
        range.flatMap { sector in (0..<length).map { UInt8(truncatingIfNeeded: sector &* 31 &+ $0 &* 7 &+ $0 >> 8) } }
    }

    func write(_ name: String, _ bytes: [UInt8]) { FileManager.default.createFile(atPath: folder + "/" + name, contents: Data(bytes)) }

    func writeSong(_ name: String, frames: Int, rate: Double = 44100, channels: UInt32 = 2, _ sample: (Int, Int) -> Int16) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: channels, interleaved: true)!
        let file = try AVAudioFile(forWriting: URL(fileURLWithPath: folder + "/" + name), settings: format.settings,
                                   commonFormat: .pcmFormatInt16, interleaved: true)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        for frame in 0..<frames { for channel in 0..<Int(channels) { buffer.int16ChannelData![0][frame * Int(channels) + channel] = sample(frame, channel) } }
        try file.write(from: buffer)
    }

    /// Three audio tracks of 10, 20 and 30 sectors in one file; the second has a gap of 2 in the first's.
    func makeAudioDisc() throws -> SCSIStorageDevice {
        write("a.bin", sectors(0..<60))
        write("a.cue", Array("""
            REM made by hand
            FILE "a.bin" BINARY\r
              TRACK 01 AUDIO\r
                TITLE "One"
                INDEX 01 00:00:00
              TRACK 02 AUDIO
                INDEX 00 00:00:10
                INDEX 01 00:00:12
              TRACK 03 AUDIO
                INDEX 01 00:00:30

            """.utf8))
        return try SCSIStorageDevice(imagePath: folder + "/a.cue", deviceKind: .compactDiscReader)
    }

    func run(_ drive: SCSIStorageDevice, _ command: [UInt8], _ data: [UInt8] = [], file: StaticString = #filePath, line: UInt = #line) -> [UInt8] {
        let outcome = drive.executeCommand(command, dataFromInitiator: data)
        XCTAssertEqual(outcome.statusByte, 0, file: file, line: line)
        return outcome.dataForInitiator
    }

    func failure(_ drive: SCSIStorageDevice, _ command: [UInt8]) -> [UInt8] {
        XCTAssertEqual(drive.executeCommand(command, dataFromInitiator: []).statusByte, 2)
        let sense = drive.executeCommand([3, 0, 0, 0, 18, 0], dataFromInitiator: []).dataForInitiator
        return [sense[2], sense[12]]
    }

    func setBlockLength(_ drive: SCSIStorageDevice, _ length: Int) {
        _ = run(drive, [0x15, 0x10, 0, 0, 12, 0], [0, 0, 0, 8, 0x82, 0, 0, 0, 0, 0, UInt8(length >> 8), UInt8(length & 255)])
    }

    let subchannel: [UInt8] = [0x42, 2, 0x40, 1, 0, 0, 0, 0, 16, 0]

    func testTableOfContentsInMinutesAndBlocks() throws {
        let drive = try makeAudioDisc()
        // As IRIX's CD audio library asks for it.
        XCTAssertEqual(run(drive, [0x43, 2, 0, 0, 0, 0, 0, 3, 0x24, 0]), [
            0, 34, 1, 3,
            0, 0x10, 1, 0, 0, 0, 2, 0,
            0, 0x10, 2, 0, 0, 0, 2, 12,
            0, 0x10, 3, 0, 0, 0, 2, 30,
            0, 0x10, 0xaa, 0, 0, 0, 2, 60])
        XCTAssertEqual(run(drive, [0x43, 2, 0, 0, 0, 0, 0xaa, 0, 12, 0]), [0, 10, 1, 3, 0, 0x10, 0xaa, 0, 0, 0, 2, 60])
        setBlockLength(drive, 2048)
        XCTAssertEqual(run(drive, [0x43, 0, 0, 0, 0, 0, 3, 0, 12, 0]), [0, 18, 1, 3, 0, 0x10, 3, 0, 0, 0, 0, 30])
        XCTAssertEqual(failure(drive, [0x43, 0, 0, 0, 0, 0, 4, 0, 12, 0]), [5, 0x24])
    }

    func testReadingAudioWithTimeCode() throws {
        let drive = try makeAudioDisc()
        XCTAssertEqual(failure(drive, [0x28, 0, 0, 0, 0, 0, 0, 0, 1, 0]), [5, 0x64], "audio is not data")
        setBlockLength(drive, 2368)
        let data = run(drive, [0xa8, 0, 0, 0, 0, 11, 0, 0, 0, 2, 0, 0])
        XCTAssertEqual(data.count, 2 * 2368)
        XCTAssertEqual(Array(data[0..<2352]), sectors(11..<12))
        XCTAssertEqual(Array(data[2352..<2368]), [0, 1, 1, 1, 0, 0, 0x11, 0, 2, 0x11, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(Array(data[2368..<4720]), sectors(12..<13))
        XCTAssertEqual(Array(data[4720..<4730]), [0, 1, 2, 1, 0, 0, 0, 0, 2, 0x12])
        setBlockLength(drive, 2352)
        XCTAssertEqual(run(drive, [0xa8, 0, 0, 0, 0, 59, 0, 0, 0, 1, 0, 0]), sectors(59..<60))
        XCTAssertEqual(failure(drive, [0xa8, 0, 0, 0, 0, 59, 0, 0, 0, 2, 0, 0]), [5, 0x21])
    }

    func testPlayingToTheEndOfATrack() throws {
        let drive = try makeAudioDisc()
        var played: [UInt8] = [], time = 0.0
        drive.audioSectorHandler = { played += $0 }
        drive.playbackClock = { time }
        XCTAssertEqual(run(drive, subchannel)[1], 0x15)
        _ = run(drive, [0x48, 0, 0, 0, 2, 1, 0, 2, 1, 0])
        for _ in 0..<9 { drive.advanceEmulatedTime(toInstructionCount: 0); time += 1.0 / 75 }
        XCTAssertEqual(played, sectors(12..<21))
        XCTAssertEqual(run(drive, subchannel), [0, 0x11, 0, 12, 1, 0x10, 2, 1, 0, 0, 2, 21, 0, 0, 0, 9])

        _ = run(drive, [0x4b, 0, 0, 0, 0, 0, 0, 0, 0, 0])
        for _ in 0..<5 { drive.advanceEmulatedTime(toInstructionCount: 0); time += 1.0 / 75 }
        XCTAssertEqual(played.count, 9 * 2352, "paused")
        XCTAssertEqual(run(drive, subchannel)[1], 0x12)
        _ = run(drive, [0x4b, 0, 0, 0, 0, 0, 0, 0, 1, 0])
        for _ in 0..<20 { drive.advanceEmulatedTime(toInstructionCount: 0); time += 1.0 / 75 }
        XCTAssertEqual(played, sectors(12..<30))
        XCTAssertEqual(run(drive, subchannel)[1], 0x13)
        XCTAssertEqual(run(drive, subchannel)[1], 0x15, "completion is reported once")
        XCTAssertEqual(failure(drive, [0x4b, 0, 0, 0, 0, 0, 0, 0, 1, 0]), [5, 0x2c])
    }

    func testRateFollowsTheClockAndSurvivesAPauseOfTheHost() throws {
        let drive = try makeAudioDisc()
        var count = 0, time = 0.0
        drive.audioSectorHandler = { _ in count += 1 }
        drive.playbackClock = { time }
        _ = run(drive, [0x47, 0, 0, 0, 2, 0, 0, 2, 60, 0])
        for _ in 0..<4010 { drive.advanceEmulatedTime(toInstructionCount: 0); time += 0.0001 }
        XCTAssertEqual(count, 31, "0.4 s, and the sector it began with")
        time += 3600
        drive.advanceEmulatedTime(toInstructionCount: 0)
        XCTAssertEqual(count, 32)
    }

    func testToshibaSearchPlaysOrWaits() throws {
        let drive = try makeAudioDisc()
        for (command, state, sector) in [
            ([0xc0, 1, 0x02, 0, 0, 0, 0, 0, 0, 0x80] as [UInt8], 0x11 as UInt8, 12 as UInt8),
            ([0xc0, 0, 0x03, 0, 0, 0, 0, 0, 0, 0x80], 0x12, 30),
            ([0xc0, 1, 0x00, 0x02, 0x45, 0, 0, 0, 0, 0x40], 0x11, 45)] {
            _ = run(drive, command)
            let answer = run(drive, subchannel)
            XCTAssertEqual([answer[1], answer[11]], [state, sector])
        }
        // Stopping as IRIX does, then reading.
        _ = run(drive, [0x1b, 0, 0, 0, 0, 0])
        _ = run(drive, [0x0b, 0, 0, 0, 0, 0])
        let answer = run(drive, subchannel)
        XCTAssertEqual([answer[1], answer[6], answer[11]], [0x15, 1, 0])
        XCTAssertEqual(failure(drive, [0xc0, 1, 0x09, 0, 0, 0, 0, 0, 0, 0x80]), [5, 0x24])
    }

    func testMixedDiscKeepsDataAndAudioApart() throws {
        write("m.bin", sectors(0..<4, length: 2048) + sectors(4..<10))
        write("m.cue", Array("FILE m.bin BINARY\nTRACK 1 MODE1/2048\nINDEX 1 0:0:0\nTRACK 2 AUDIO\nPREGAP 00:00:03\nINDEX 01 00:00:04\n".utf8))
        let drive = try SCSIStorageDevice(imagePath: folder + "/m.cue", deviceKind: .compactDiscReader)
        XCTAssertEqual(run(drive, [0x28, 0, 0, 0, 0, 5, 0, 0, 2, 0]), Array(sectors(1..<2, length: 2048)[512..<1536]), "512-byte blocks")
        let contents = run(drive, [0x43, 2, 0, 0, 0, 0, 0, 1, 0, 0])
        XCTAssertEqual([contents[5], contents[13], contents[19]], [0x14, 0x10, 7])
        setBlockLength(drive, 2352)
        XCTAssertEqual(run(drive, [0xa8, 0, 0, 0, 0, 7, 0, 0, 0, 1, 0, 0]), sectors(4..<5))
        XCTAssertEqual(failure(drive, [0xa8, 0, 0, 0, 0, 3, 0, 0, 0, 1, 0, 0]), [5, 0x64])
        XCTAssertEqual(failure(drive, [0x48, 0, 0, 0, 1, 1, 0, 2, 1, 0]), [5, 0x64])
    }

    func testRawDataImageIsRecognized() throws {
        var raw: [UInt8] = []
        for sector in 0..<3 {
            raw += [0] + [UInt8](repeating: 255, count: 10) + [0, 0, 2, UInt8(sector), 1]
            raw += sectors(sector..<sector + 1, length: 2048)
            raw += [UInt8](repeating: 9, count: 288)
        }
        write("raw.bin", raw)
        let drive = try SCSIStorageDevice(imagePath: folder + "/raw.bin", deviceKind: .compactDiscReader)
        XCTAssertEqual(drive.logicalBlockCount, 12)
        XCTAssertEqual(run(drive, [0x28, 0, 0, 0, 0, 8, 0, 0, 4, 0]), sectors(2..<3, length: 2048))
    }

    func testFolderOfSongsBecomesAnAudioDisc() throws {
        try writeSong("10 last.aiff", frames: 588 * 2) { _, _ in 3 }
        try writeSong("2 first.wav", frames: 1000) { frame, channel in Int16(truncatingIfNeeded: frame * 97 + channel * 5000) }
        try writeSong("3 slow.wav", frames: 48000, rate: 48000, channels: 1) { frame, _ in Int16(10000 * sin(Double(frame) * 2 * .pi * 1000 / 48000)) }
        write("cover.jpg", [1, 2, 3])
        let drive = try SCSIStorageDevice(imagePath: folder, deviceKind: .compactDiscReader)
        let contents = run(drive, [0x43, 2, 0, 0, 0, 0, 0, 1, 0, 0])
        XCTAssertEqual(contents[3], 3)
        XCTAssertEqual([contents[9...11], contents[17...19], contents[25...27], contents[33...35]].map(Array.init),
                       [[0, 2, 0], [0, 2, 2], [0, 3, 2], [0, 3, 4]])
        setBlockLength(drive, 2352)
        let first = run(drive, [0xa8, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 0])
        for index in 0..<2000 {
            let expected = Int16(truncatingIfNeeded: index / 2 * 97 + index % 2 * 5000)
            XCTAssertEqual(Int16(bitPattern: UInt16(first[index * 2]) | UInt16(first[index * 2 + 1]) << 8), expected)
        }
        XCTAssertTrue(first[4000...].allSatisfy { $0 == 0 }, "the rest of the last sector is silent")
        // The mono song at 48 kHz arrives on both channels as the same tone.
        let slow = run(drive, [0xa8, 0, 0, 0, 0, 32, 0, 0, 0, 2, 0, 0])
        let samples = stride(from: 0, to: slow.count, by: 2).map { Int16(bitPattern: UInt16(slow[$0]) | UInt16(slow[$0 + 1]) << 8) }
        XCTAssertTrue(stride(from: 0, to: samples.count, by: 2).allSatisfy { samples[$0] == samples[$0 + 1] })
        XCTAssertEqual(Double(samples.max()!), 10000, accuracy: 100)
        let left = stride(from: 0, to: samples.count, by: 2).map { samples[$0] }
        let crossings = zip(left, left.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
        XCTAssertEqual(Double(crossings), 1000 * 1176 / 44100, accuracy: 1)
    }

    func testDiscsThatCannotBeUsed() throws {
        XCTAssertThrowsError(try CompactDisc(path: folder)) { XCTAssertEqual($0 as? CompactDiscError, .noSongs(URL(fileURLWithPath: self.folder).lastPathComponent)) }
        write("b.bin", sectors(0..<5))
        for sheet in ["", "FILE \"b.bin\" BINARY\n", "TRACK 01 AUDIO\n", "FILE \"gone.bin\" BINARY\nTRACK 01 AUDIO\nINDEX 01 00:00:00\n",
                      "FILE \"b.bin\" BINARY\nTRACK 01 AUDIO\nINDEX 01 00:00:05\n", "FILE \"b.bin\" BINARY\nTRACK 01 AUDIO\n",
                      "FILE \"b.bin\" BINARY\nTRACK 01 CDG\nINDEX 01 00:00:00\n", "FILE\n", "FILE \"b.bin\" BINARY\nTRACK 01 AUDIO\nINDEX\n"] {
            write("b.cue", Array(sheet.utf8))
            XCTAssertThrowsError(try CompactDisc(path: folder + "/b.cue"), sheet)
        }
    }
}
