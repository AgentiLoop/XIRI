// CompactDisc.swift — what is on a disc in the CD-ROM drive: numbered tracks
// of 2352-byte sectors, 75 a second, from an image, a CUE sheet with its files,
// or a folder of songs, which becomes an audio CD.
//
// Sectors are counted from the start of the program area, which is 00:02:00 in
// the disc's own time. Audio is 44.1 kHz, 16 bits, stereo, low byte first.

import AVFoundation
import UniformTypeIdentifiers

public enum CompactDiscError: LocalizedError, Equatable {
    case noSongs(String), cueSheet(String), missingFile(String)
    public var errorDescription: String? {
        switch self {
        case .noSongs(let name): return "There are no songs the Mac can play in “\(name)”."
        case .cueSheet(let problem): return "The CUE sheet could not be used: \(problem)."
        case .missingFile(let name): return "The CUE sheet names the file “\(name)”, which could not be read."
        }
    }
}

final class CompactDisc {
    static let sectorsPerSecond = 75, leadInSectors = 150
    static let audioSectorLength = 2352, dataSectorLength = 2048, framesPerSector = 588
    /// The last time of day the disc's clock can show, 99:59:74.
    static let largestSectorCount = 100 * 60 * sectorsPerSecond - leadInSectors - 1

    struct Track: Equatable {
        var number: Int, isAudio: Bool, start: Int
    }

    private enum Source {
        /// `length` bytes a sector, the user data of a data sector at `dataOffset`.
        case file(FileHandle, offset: UInt64, length: Int, dataOffset: Int, isBigEndian: Bool)
        case song(Song)
        case silence
    }
    private struct Segment { var start: Int, count: Int, source: Source }

    let path: String
    private(set) var tracks: [Track] = []
    private(set) var leadOut = 0
    /// Songs of a folder that found no room.
    private(set) var omittedSongCount = 0
    private var segments: [Segment] = []
    /// An image of 2048-byte sectors, read as it is: SGI's need not end on a sector.
    private var plainImage: (handle: FileHandle, byteCount: UInt64)?
    private var recentSongs: [Song] = []

    init(path: String) throws {
        self.path = path
        let url = URL(fileURLWithPath: path)
        var isFolder: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: path, isDirectory: &isFolder)
        if isFolder.boolValue {
            let files = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            try addSongs(files.filter(Self.isSong).sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            })
        } else if url.pathExtension.lowercased() == "cue" {
            try addCueSheet(url)
        } else if Self.isSong(url) {
            try addSongs([url])
        } else {
            let handle = try FileHandle(forReadingFrom: url), size = try handle.seekToEnd()
            tracks = [Track(number: 1, isAudio: false, start: 0)]
            try handle.seek(toOffset: 0)
            let head = [UInt8](try handle.read(upToCount: 16) ?? Data())
            if head.count == 16, head[0..<12] == [0, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 0] {
                // Whole sectors with their synchronisation pattern and header.
                leadOut = Int(size) / Self.audioSectorLength
                segments = [Segment(start: 0, count: leadOut, source: .file(handle, offset: 0, length: Self.audioSectorLength,
                                                                          dataOffset: head[15] == 2 ? 24 : 16, isBigEndian: false))]
            } else {
                leadOut = Int((size + UInt64(Self.dataSectorLength) - 1) / UInt64(Self.dataSectorLength))
                plainImage = (handle, size)
            }
        }
    }

    // MARK: Reading

    /// What a computer sees of the disc: 2048 bytes a sector.
    var dataByteCount: UInt64 { plainImage?.byteCount ?? UInt64(leadOut * Self.dataSectorLength) }

    func track(at sector: Int) -> Track? {
        sector < leadOut ? tracks.last { $0.start <= sector } ?? tracks.first : nil
    }

    func end(of track: Track) -> Int { tracks.first { $0.number > track.number }?.start ?? leadOut }

    /// Bytes of data tracks; nil if part of it is audio.
    func readData(offset: UInt64, byteCount: Int) throws -> [UInt8]? {
        if let plainImage {
            try plainImage.handle.seek(toOffset: offset)
            return Self.padded(try plainImage.handle.read(upToCount: byteCount), to: byteCount)
        }
        var bytes: [UInt8] = []
        var sector = Int(offset) / Self.dataSectorLength
        let skipped = Int(offset) % Self.dataSectorLength
        while bytes.count < skipped + byteCount {
            guard let track = track(at: sector), !track.isAudio, let segment = segment(at: sector) else { return nil }
            switch segment.source {
            case .file(let handle, let offset, let length, let dataOffset, _):
                try handle.seek(toOffset: offset + UInt64((sector - segment.start) * length + dataOffset))
                bytes += Self.padded(try handle.read(upToCount: Self.dataSectorLength), to: Self.dataSectorLength)
            case .song, .silence:
                bytes += [UInt8](repeating: 0, count: Self.dataSectorLength)
            }
            sector += 1
        }
        return Array(bytes[skipped..<skipped + byteCount])
    }

    /// The 2352 bytes of an audio sector; nil on a data track and past the end.
    func readAudio(sector: Int) throws -> [UInt8]? {
        guard let track = track(at: sector), track.isAudio, let segment = segment(at: sector) else { return nil }
        switch segment.source {
        case .file(let handle, let offset, let length, _, let isBigEndian):
            try handle.seek(toOffset: offset + UInt64((sector - segment.start) * length))
            var bytes = Self.padded(try handle.read(upToCount: Self.audioSectorLength), to: Self.audioSectorLength)
            if isBigEndian { for index in stride(from: 0, to: bytes.count, by: 2) { bytes.swapAt(index, index + 1) } }
            return bytes
        case .song(let song):
            keepReady(song, following: segment)
            return song.sector(sector - segment.start)
        case .silence:
            return [UInt8](repeating: 0, count: Self.audioSectorLength)
        }
    }

    private func segment(at sector: Int) -> Segment? { segments.first { $0.start <= sector && sector < $0.start + $0.count } }

    private static func padded(_ data: Data?, to count: Int) -> [UInt8] {
        let bytes = [UInt8](data ?? Data())
        return bytes.count < count ? bytes + [UInt8](repeating: 0, count: count - bytes.count) : bytes
    }

    /// Decodes the next song while this one plays, and forgets the oldest: a full disc is 800 MB.
    private func keepReady(_ song: Song, following segment: Segment) {
        guard recentSongs.last !== song else { return }
        recentSongs.removeAll { $0 === song }
        recentSongs.append(song)
        if recentSongs.count > 3 { recentSongs.removeFirst().forget() }
        if case .song(let next)? = self.segment(at: segment.start + segment.count)?.source {
            DispatchQueue.global(qos: .userInitiated).async { next.decode() }
        }
    }

    // MARK: Songs

    private static func isSong(_ url: URL) -> Bool { UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true }

    private func addSongs(_ files: [URL]) throws {
        let songs = files.compactMap { Song(url: $0) }
        guard !songs.isEmpty else { throw CompactDiscError.noSongs(URL(fileURLWithPath: path).lastPathComponent) }
        for song in songs {
            guard tracks.count < 99, leadOut + song.sectorCount <= Self.largestSectorCount else { omittedSongCount += 1; continue }
            tracks.append(Track(number: tracks.count + 1, isAudio: true, start: leadOut))
            append(.song(song), count: song.sectorCount)
        }
        guard !tracks.isEmpty else { throw CompactDiscError.noSongs(URL(fileURLWithPath: path).lastPathComponent) }
    }

    private func append(_ source: Source, count: Int) {
        guard count > 0 else { return }
        segments.append(Segment(start: leadOut, count: count, source: source))
        leadOut += count
    }

    // MARK: CUE sheets

    private struct CueTrack {
        var number: Int, mode: String, pregap = 0, postgap = 0, gapStart: Int? = nil, start: Int? = nil
        var isAudio: Bool { mode == "AUDIO" }
        var firstSector: Int { gapStart ?? start ?? 0 }
        /// Bytes a sector, and where the user data starts in it.
        var layout: (length: Int, dataOffset: Int)? {
            switch mode {
            case "AUDIO": return (2352, 0)
            case "MODE1/2048", "MODE2/2048": return (2048, 0)
            case "MODE1/2352": return (2352, 16)
            case "MODE2/2352": return (2352, 24)
            case "MODE2/2336": return (2336, 8)
            default: return nil
            }
        }
    }

    private func addCueSheet(_ url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw CompactDiscError.cueSheet("it is not a text file")
        }
        var file: (name: String, type: String)?, fileTracks: [CueTrack] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let words = Self.words(of: line)
            guard let command = words.first?.uppercased() else { continue }
            func time() throws -> Int {
                let parts = (words.last ?? "").split(separator: ":").compactMap { Int($0) }
                guard parts.count == 3, parts.allSatisfy({ $0 >= 0 }) else { throw CompactDiscError.cueSheet("“\(line)” has no time") }
                return (parts[0] * 60 + parts[1]) * Self.sectorsPerSecond + parts[2]
            }
            switch command {
            case "FILE":
                if let file { try addCueFile(named: file.name, type: file.type, tracks: fileTracks, beside: url) }
                guard words.count >= 3 else { throw CompactDiscError.cueSheet("“\(line)” is incomplete") }
                file = (words[1], words[2].uppercased())
                fileTracks = []
            case "TRACK":
                guard file != nil, words.count >= 3, let number = Int(words[1]), (1...99).contains(number) else {
                    throw CompactDiscError.cueSheet("“\(line)” is out of place")
                }
                fileTracks.append(CueTrack(number: number, mode: words[2].uppercased()))
            case "INDEX", "PREGAP", "POSTGAP":
                guard let last = fileTracks.indices.last else { throw CompactDiscError.cueSheet("“\(line)” is out of place") }
                let sector = try time()
                if command == "PREGAP" { fileTracks[last].pregap = sector }
                else if command == "POSTGAP" { fileTracks[last].postgap = sector }
                else if Int(words[1]) == 0 { fileTracks[last].gapStart = sector }
                else if Int(words[1]) == 1 { fileTracks[last].start = sector }
            default: break // titles, remarks and further indexes
            }
        }
        if let file { try addCueFile(named: file.name, type: file.type, tracks: fileTracks, beside: url) }
        guard !tracks.isEmpty else { throw CompactDiscError.cueSheet("it has no tracks") }
        guard leadOut <= Self.largestSectorCount, zip(tracks, tracks.dropFirst()).allSatisfy({ $0.number < $1.number && $0.start < $1.start }) else {
            throw CompactDiscError.cueSheet("its tracks are not in order, or too long")
        }
    }

    /// Words, of which quotation marks may hold several together.
    private static func words(of line: Substring) -> [String] {
        line.split(separator: "\"", omittingEmptySubsequences: false).enumerated().flatMap { index, part in
            index % 2 == 1 ? [String(part)] : part.split(whereSeparator: \.isWhitespace).map(String.init)
        }
    }

    private func addCueFile(named name: String, type: String, tracks cueTracks: [CueTrack], beside sheet: URL) throws {
        // Sheets made elsewhere can name a folder that is not here.
        let folder = sheet.deletingLastPathComponent()
        let lastName = name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? name
        let url = [name.hasPrefix("/") ? URL(fileURLWithPath: name) : folder.appendingPathComponent(name), folder.appendingPathComponent(lastName)]
            .first { FileManager.default.isReadableFile(atPath: $0.path) }
        guard let url else { throw CompactDiscError.missingFile(name) }
        let song = type == "BINARY" || type == "MOTOROLA" ? nil : Song(url: url)
        let handle = song == nil ? try? FileHandle(forReadingFrom: url) : nil
        guard song != nil || (handle != nil && (type == "BINARY" || type == "MOTOROLA")) else { throw CompactDiscError.missingFile(name) }
        var offset: UInt64 = 0
        let byteCount = try handle?.seekToEnd() ?? 0
        for (index, track) in cueTracks.enumerated() {
            guard let start = track.start, track.firstSector <= start, let layout = track.layout, song == nil || track.isAudio else {
                throw CompactDiscError.cueSheet("track \(track.number) is of an unknown kind or has no start")
            }
            let next = index + 1 < cueTracks.count ? cueTracks[index + 1].firstSector : nil
            // Sectors before the first track of the file count as part of it.
            let first = index == 0 ? 0 : track.firstSector
            let fileEnd = song?.sectorCount ?? first + Int((byteCount - min(offset, byteCount)) / UInt64(layout.length))
            let end = next ?? fileEnd
            guard start < end, end <= fileEnd else { throw CompactDiscError.cueSheet("track \(track.number) does not fit into its file") }
            append(.silence, count: track.pregap)
            tracks.append(Track(number: track.number, isAudio: track.isAudio, start: leadOut + start - first))
            if let song {
                // One piece for the whole file, so that its sectors keep their places.
                if index == 0 { append(.song(song), count: end) } else { segments[segments.count - 1].count += end - first; leadOut += end - first }
                guard track.pregap == 0 || index == 0, track.postgap == 0 || next == nil else {
                    throw CompactDiscError.cueSheet("silence inside a sound file is not supported")
                }
            } else if let handle {
                append(.file(handle, offset: offset, length: layout.length, dataOffset: layout.dataOffset, isBigEndian: type == "MOTOROLA"),
                       count: end - first)
                offset += UInt64((end - first) * layout.length)
            }
            append(.silence, count: track.postgap)
        }
    }
}

/// A sound file of any kind the Mac can read, as CD audio.
private final class Song {
    private static let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 44100, channels: 2, interleaved: true)!
    private let url: URL
    let sectorCount: Int
    private let lock = NSLock()
    private var samples: Data?

    init?(url: URL) {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0, file.fileFormat.sampleRate > 0 else { return nil }
        self.url = url
        let frames = (Double(file.length) * Self.format.sampleRate / file.fileFormat.sampleRate).rounded(.up)
        sectorCount = (Int(frames) + CompactDisc.framesPerSector - 1) / CompactDisc.framesPerSector
    }

    func sector(_ index: Int) -> [UInt8] {
        lock.lock(); defer { lock.unlock() }
        let samples = decodedSamples(), length = CompactDisc.audioSectorLength
        let start = min(index * length, samples.count), end = min(start + length, samples.count)
        return [UInt8](samples[start..<end]) + [UInt8](repeating: 0, count: length - (end - start))
    }

    func decode() { lock.lock(); _ = decodedSamples(); lock.unlock() }

    func forget() { lock.lock(); samples = nil; lock.unlock() }

    /// What cannot be read is silent.
    private func decodedSamples() -> Data {
        if let samples { return samples }
        var decoded = Data(capacity: sectorCount * CompactDisc.audioSectorLength)
        let format = Self.format
        // Sixteen-bit files at the CD's rate pass unchanged.
        if let probe = try? AVAudioFile(forReading: url),
           let file = probe.fileFormat.sampleRate == format.sampleRate
            ? try? AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: true) : probe,
           let converter = AVAudioConverter(from: file.processingFormat, to: format),
           let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32768),
           let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32768) {
            converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            var status = AVAudioConverterOutputStatus.haveData
            while status == .haveData {
                output.frameLength = 0
                status = converter.convert(to: output, error: nil) { _, inputStatus in
                    guard file.framePosition < file.length, (try? file.read(into: input)) != nil, input.frameLength > 0 else {
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                    inputStatus.pointee = .haveData
                    return input
                }
                if output.frameLength > 0, let channel = output.int16ChannelData {
                    decoded.append(UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength) * 2))
                }
            }
        }
        samples = decoded
        return decoded
    }
}
