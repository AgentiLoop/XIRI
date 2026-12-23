// ExpressGraphicsMetalRenderer.swift
// Draws the GR2 board's pixels on the GPU. The command interpreters decode
// the FIFO and record primitives here; a compute shader carries them out on
// the pixel words, which live in a buffer the CPU and GPU share.
// Primitives are sorted into 32 x 32 pixel tiles. Every pixel walks its own
// tile's list in the order the guest sent it, so raster operations, plane
// masks and clipping IDs give the same words as the software path, which
// stays as the reference. Copies between places on the screen are separate
// passes between two lists.
// Nothing waits for the GPU until the guest or the host reads pixels.
// The caller serialises access (ExpressGraphics.displayStateLock).

import Foundation
import Metal

/// Device, queue and pipelines, compiled once a process. The scanout uses the
/// same queue, so a frame it composes follows everything submitted before it.
final class ExpressGraphicsMetalContext {
    static let shared = ExpressGraphicsMetalContext()

    let device: MTLDevice
    let queue: MTLCommandQueue
    let drawPipeline: MTLComputePipelineState
    let copyOutPipeline: MTLComputePipelineState
    let copyInPipeline: MTLComputePipelineState

    private init?() {
        // The shader must round as the software path does.
        let options = MTLCompileOptions()
        options.fastMathEnabled = false
        guard let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory, device.supportsFamily(.apple4),
              let queue = device.makeCommandQueue() else { return nil }
        do {
            let library = try device.makeLibrary(source: ExpressGraphicsMetalRenderer.shader, options: options)
            func pipeline(_ name: String) throws -> MTLComputePipelineState? {
                guard let function = library.makeFunction(name: name) else { return nil }
                return try device.makeComputePipelineState(function: function)
            }
            guard let draw = try pipeline("gr2Draw"), let copyOut = try pipeline("gr2CopyOut"),
                  let copyIn = try pipeline("gr2CopyIn") else { return nil }
            (drawPipeline, copyOutPipeline, copyInPipeline) = (draw, copyOut, copyIn)
        } catch {
            FileHandle.standardError.write("xiri: Metal renderer unavailable: \(error)\n".data(using: .utf8)!)
            return nil
        }
        self.device = device
        self.queue = queue
    }
}

final class ExpressGraphicsMetalRenderer {
    enum Kind: UInt32 {
        case box = 0, flatPolygon, shadedTriangle, line, windowSystemLine, bitmap, tile, imageRow, sourceRun, smoothLine
    }

    private static let width = ExpressGraphicsFrameBuffer.width, height = ExpressGraphicsFrameBuffer.height
    private static let tileSize = 32
    private static let tileColumns = width / tileSize, tileRows = height / tileSize
    private static let tileCount = tileColumns * tileRows
    private static let recordWordCount = 29
    private static let none = UInt32.max
    private static let recordCapacity = 4096
    private static let dataCapacity = 1 << 18
    /// Tile list entries a batch; it also bounds how long one batch runs.
    private static let entryCapacity = 1 << 18
    private static let tileTableCapacity = 1 << 14
    private static let batchCount = 4

    /// Everything the CPU writes for one command buffer. Not reused before
    /// that command buffer has completed.
    private final class Batch {
        let records: MTLBuffer, data: MTLBuffer, entries: MTLBuffer, tiles: MTLBuffer
        var command: MTLCommandBuffer?

        init?(device: MTLDevice) {
            func buffer(_ words: Int) -> MTLBuffer? { device.makeBuffer(length: words * 4, options: .storageModeShared) }
            guard let records = buffer(recordCapacity * recordWordCount), let data = buffer(dataCapacity),
                  let entries = buffer(entryCapacity), let tiles = buffer(tileTableCapacity * 3) else { return nil }
            (self.records, self.data, self.entries, self.tiles) = (records, data, entries, tiles)
        }
        func words(_ buffer: MTLBuffer) -> UnsafeMutablePointer<UInt32> {
            buffer.contents().assumingMemoryBound(to: UInt32.self)
        }
    }

    private let context: ExpressGraphicsMetalContext
    /// Row 0 is the bottom scanline.
    let pixelBuffer: MTLBuffer
    /// A byte a pixel, set when its colour planes are drawn; the presenting
    /// scanout clears it.
    let paintedBuffer: MTLBuffer
    /// The Z option's planes; one word without them.
    private let depthBuffer: MTLBuffer
    private let scratchBuffer: MTLBuffer
    private var batches = [Batch]()
    private var batchIndex = 0
    private var encoder: MTLComputeCommandEncoder?
    private var lastSubmitted: MTLCommandBuffer?

    private var recordCount = 0, firstRecordOfList = 0
    private var dataCount = 0, plannedEntryCount = 0, entryCount = 0, tileTableCount = 0
    private var hasWork: Bool { recordCount > 0 || encoder != nil }
    /// The last clip list, stipple, tile and depth style of this batch, not stored again.
    private var kept = [(words: [UInt32], offset: UInt32)](repeating: ([], 0), count: 4)

    private(set) var submittedBatchCount = 0
    private(set) var recordedPrimitiveCount = 0
    private(set) var failedBatchCount = 0

    init?(hasDepthPlanes: Bool = false) {
        let byteCount = Self.width * Self.height * 4, depthByteCount = hasDepthPlanes ? byteCount : 4
        guard let context = ExpressGraphicsMetalContext.shared,
              let pixels = context.device.makeBuffer(length: byteCount, options: .storageModeShared),
              let painted = context.device.makeBuffer(length: byteCount / 4, options: .storageModeShared),
              let depth = context.device.makeBuffer(length: depthByteCount, options: .storageModeShared),
              let scratch = context.device.makeBuffer(length: byteCount, options: .storageModePrivate),
              let batch = Batch(device: context.device) else { return nil }
        memset(pixels.contents(), 0, byteCount)
        memset(painted.contents(), 0, byteCount / 4)
        memset(depth.contents(), 0, depthByteCount)
        (self.context, pixelBuffer, paintedBuffer, depthBuffer, scratchBuffer) = (context, pixels, painted, depth, scratch)
        batches = [batch]
    }

    deinit { encoder?.endEncoding() }

    // MARK: Reading

    /// The pixel words after everything recorded so far has been drawn.
    func finishedPixelWords() -> UnsafePointer<UInt32> {
        if hasWork { submit() }
        if let command = lastSubmitted {
            command.waitUntilCompleted()
            noteCompletion(of: command)
            lastSubmitted = nil
            for batch in batches where batch.command === command { batch.command = nil }
        }
        return UnsafePointer(pixelBuffer.contents().assumingMemoryBound(to: UInt32.self))
    }

    func finishedDepthWords() -> UnsafePointer<UInt32> {
        _ = finishedPixelWords()
        return UnsafePointer(depthBuffer.contents().assumingMemoryBound(to: UInt32.self))
    }

    private func noteCompletion(of command: MTLCommandBuffer) {
        guard command.status == .error else { return }
        failedBatchCount += 1
        let reason = command.error.map { "\($0)" } ?? "unknown"
        FileHandle.standardError.write("xiri: Metal drawing failed, pixels may be wrong: \(reason)\n".data(using: .utf8)!)
    }

    // MARK: Recording

    /// Bounds are screen pixels with y up, right and top exclusive; the
    /// caller may pass more than the screen. False when nothing is covered.
    /// With a style (ExpressGraphicsFragmentStyle.shaderWord) the source is a
    /// packed colour, else the planes themselves.
    @discardableResult
    func draw(_ kind: Kind, left: Int, bottom: Int, right: Int, top: Int, source: UInt32, writeMask: UInt32,
              rasterOperation: UInt32, clip: [UInt32] = [], stipple: [UInt32] = [], tile: [UInt32] = [],
              data: [UInt32] = [], parameters: [UInt32] = [], style: UInt32 = 0,
              depthStyle: [UInt32] = [], depthPlane: [UInt32] = []) -> Bool {
        let left = max(left, 0), bottom = max(bottom, 0)
        let right = min(right, Self.width), top = min(top, Self.height)
        guard left < right, bottom < top, writeMask != 0 || !depthStyle.isEmpty else { return false }
        let coveredTiles = ((right - 1) / Self.tileSize - left / Self.tileSize + 1)
            * ((top - 1) / Self.tileSize - bottom / Self.tileSize + 1)
        reserve(records: 1, data: clip.count + stipple.count + tile.count + depthStyle.count + data.count, entries: coveredTiles)
        let clipOffset = keptOffset(0, clip), stippleOffset = keptOffset(1, stipple), tileOffset = keptOffset(2, tile)
        let depthOffset = keptOffset(3, depthStyle)
        let dataOffset = tile.isEmpty ? append(data) : tileOffset
        let batch = batches[batchIndex]
        let record = batch.words(batch.records) + recordCount * Self.recordWordCount
        record[0] = kind.rawValue
        record[1] = UInt32(left); record[2] = UInt32(bottom); record[3] = UInt32(right); record[4] = UInt32(top)
        record[5] = source; record[6] = writeMask; record[7] = rasterOperation & 0xf
        record[8] = clipOffset; record[9] = stippleOffset; record[10] = dataOffset
        for index in 0..<9 { record[11 + index] = index < parameters.count ? parameters[index] : 0 }
        record[20] = style; record[21] = depthOffset
        for index in 0..<7 { record[22 + index] = index < depthPlane.count ? depthPlane[index] : 0 }
        recordCount += 1
        recordedPrimitiveCount += 1
        plannedEntryCount += coveredTiles
        return true
    }

    /// One pixel. Pixels that arrive from left to right in the same state
    /// share a record.
    func drawPixel(x: Int, y: Int, source: UInt32, writeMask: UInt32, rasterOperation: UInt32, clip: [UInt32],
                   style: UInt32 = 0, depthStyle: [UInt32] = [], depthPlane: [UInt32] = []) {
        guard x >= 0, x < Self.width, y >= 0, y < Self.height, writeMask != 0 || !depthStyle.isEmpty else { return }
        if recordCount > firstRecordOfList, dataCount < Self.dataCapacity, plannedEntryCount < Self.entryCapacity {
            let batch = batches[batchIndex]
            let last = batch.words(batch.records) + (recordCount - 1) * Self.recordWordCount
            if last[0] == Kind.sourceRun.rawValue, last[3] == UInt32(x), last[2] == UInt32(y), last[6] == writeMask, last[20] == style,
               last[7] == rasterOperation & 0xf, last[8] == (clip.isEmpty ? Self.none : kept[0].offset),
               last[21] == (depthStyle.isEmpty ? Self.none : kept[3].offset), depthStyle.isEmpty || kept[3].words == depthStyle,
               depthPlane.indices.allSatisfy({ last[22 + $0] == depthPlane[$0] }),
               clip.isEmpty || kept[0].words == clip, Int(last[10] + last[3] - last[1]) == dataCount {
                batch.words(batch.data)[dataCount] = source
                dataCount += 1
                last[3] += 1
                if x % Self.tileSize == 0 { plannedEntryCount += 1 }
                return
            }
        }
        draw(.sourceRun, left: x, bottom: y, right: x + 1, top: y + 1, source: 0, writeMask: writeMask,
             rasterOperation: rasterOperation, clip: clip, data: [source], style: style, depthStyle: depthStyle, depthPlane: depthPlane)
    }

    /// Copies the planes of the write mask between boxes that may overlap.
    /// Both boxes must lie on the screen.
    func copy(sourceX: Int, sourceY: Int, width: Int, height: Int, destinationX: Int, destinationY: Int, writeMask: UInt32) {
        guard width > 0, height > 0, writeMask != 0 else { return }
        encodeList()
        let encoder = openEncoder()
        var arguments = [UInt32(sourceX), UInt32(sourceY), UInt32(destinationX), UInt32(destinationY),
                         UInt32(width), UInt32(height), writeMask]
        encoder.setBuffer(pixelBuffer, offset: 0, index: 0)
        encoder.setBuffer(scratchBuffer, offset: 0, index: 1)
        encoder.setBytes(&arguments, length: arguments.count * 4, index: 2)
        encoder.setBuffer(paintedBuffer, offset: 0, index: 3)
        for pipeline in [context.copyOutPipeline, context.copyInPipeline] {
            encoder.setComputePipelineState(pipeline)
            encoder.dispatchThreads(MTLSize(width: width, height: height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
        }
    }

    private func reserve(records: Int, data: Int, entries: Int) {
        if recordCount + records > Self.recordCapacity || dataCount + data > Self.dataCapacity
            || plannedEntryCount + entries > Self.entryCapacity
            || tileTableCount + Self.tileCount > Self.tileTableCapacity {
            submit()
        }
    }

    private func append(_ words: [UInt32]) -> UInt32 {
        guard !words.isEmpty else { return Self.none }
        let offset = dataCount, batch = batches[batchIndex]
        words.withUnsafeBufferPointer { (batch.words(batch.data) + offset).update(from: $0.baseAddress!, count: words.count) }
        dataCount += words.count
        return UInt32(offset)
    }

    private func keptOffset(_ slot: Int, _ words: [UInt32]) -> UInt32 {
        guard !words.isEmpty else { return Self.none }
        if kept[slot].words != words { kept[slot] = (words, append(words)) }
        return kept[slot].offset
    }

    // MARK: Submitting

    private func openEncoder() -> MTLComputeCommandEncoder {
        if let encoder { return encoder }
        return autoreleasepool {
            // The queue and device outlive this; Metal returns nil only when
            // it cannot allocate, after which nothing could be drawn.
            let command = context.queue.makeCommandBuffer()!
            let encoder = command.makeComputeCommandEncoder()!
            batches[batchIndex].command = command
            self.encoder = encoder
            return encoder
        }
    }

    /// Sorts the records since the last copy into tiles and encodes them.
    private func encodeList() {
        guard recordCount > firstRecordOfList else { return }
        let batch = batches[batchIndex]
        let records = batch.words(batch.records), entries = batch.words(batch.entries), table = batch.words(batch.tiles)
        var counts = [UInt32](repeating: 0, count: Self.tileCount)
        func forEachTile(of record: Int, _ body: (Int) -> Void) {
            let words = records + record * Self.recordWordCount
            let firstColumn = Int(words[1]) / Self.tileSize, lastColumn = (Int(words[3]) - 1) / Self.tileSize
            for row in Int(words[2]) / Self.tileSize...(Int(words[4]) - 1) / Self.tileSize {
                for column in firstColumn...lastColumn { body(row * Self.tileColumns + column) }
            }
        }
        for record in firstRecordOfList..<recordCount { forEachTile(of: record) { counts[$0] += 1 } }
        let firstTile = tileTableCount
        for tile in 0..<Self.tileCount where counts[tile] > 0 {
            table[tileTableCount * 3] = UInt32(tile)
            table[tileTableCount * 3 + 1] = UInt32(entryCount)
            table[tileTableCount * 3 + 2] = counts[tile]
            tileTableCount += 1
            let first = entryCount
            entryCount += Int(counts[tile])
            counts[tile] = UInt32(first) // From here the next free entry.
        }
        for record in firstRecordOfList..<recordCount {
            forEachTile(of: record) { entries[Int(counts[$0])] = UInt32(record); counts[$0] += 1 }
        }
        firstRecordOfList = recordCount
        let encoder = openEncoder()
        encoder.setComputePipelineState(context.drawPipeline)
        encoder.setBuffer(pixelBuffer, offset: 0, index: 0)
        encoder.setBuffer(batch.records, offset: 0, index: 1)
        encoder.setBuffer(batch.data, offset: 0, index: 2)
        encoder.setBuffer(batch.entries, offset: 0, index: 3)
        encoder.setBuffer(batch.tiles, offset: firstTile * 12, index: 4)
        encoder.setBuffer(paintedBuffer, offset: 0, index: 5)
        encoder.setBuffer(depthBuffer, offset: 0, index: 6)
        let groupWidth = min(256, context.drawPipeline.maxTotalThreadsPerThreadgroup)
        encoder.dispatchThreads(MTLSize(width: (tileTableCount - firstTile) * Self.tileSize * Self.tileSize, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: groupWidth, height: 1, depth: 1))
    }

    /// Hands everything recorded to the GPU without waiting for it.
    func submit() {
        guard hasWork else { return }
        encodeList()
        encoder?.endEncoding()
        encoder = nil
        let command = batches[batchIndex].command!
        command.commit()
        lastSubmitted = command
        submittedBatchCount += 1
        recordCount = 0; firstRecordOfList = 0; dataCount = 0
        plannedEntryCount = 0; entryCount = 0; tileTableCount = 0
        for slot in kept.indices { kept[slot] = ([], 0) }
        // The next batch is the oldest; wait if the GPU still reads it.
        if batches.count < Self.batchCount, let batch = Batch(device: context.device) {
            batches.append(batch)
            batchIndex = batches.count - 1
            return
        }
        batchIndex = (batchIndex + 1) % batches.count
        if let oldest = batches[batchIndex].command {
            oldest.waitUntilCompleted()
            if oldest !== lastSubmitted { noteCompletion(of: oldest) }
            batches[batchIndex].command = nil
        }
    }

    // MARK: Shader

    static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    #pragma METAL fp contract(off)

    struct Record {
        uint kind; int left, bottom, right, top;
        uint source, writeMask, operation, clip, stipple, data;
        int p[9];
        uint style, depthStyle;
        float plane[7];
    };

    uint combine(uint operation, uint s, uint d) {
        switch (operation) {
        case 0: return 0;
        case 1: return s & d;
        case 2: return s & ~d;
        case 3: return s;
        case 4: return ~s & d;
        case 5: return d;
        case 6: return s ^ d;
        case 7: return s | d;
        case 8: return ~(s | d);
        case 9: return ~(s ^ d);
        case 10: return ~d;
        case 11: return s | ~d;
        case 12: return ~s;
        case 13: return ~s | d;
        case 14: return ~(s & d);
        default: return ~0u;
        }
    }

    uint eightBit(float value) { return uint(min(255.0f, max(0.0f, floor(value * 256.0f)))); }

    // Colours and planes as in ExpressGraphicsFragmentStyle; the style word
    // is its shaderWord. A packed colour has red in the low byte; a colour
    // index stands alone.
    uint packedColor(uint style, float4 color) {
        if (((style >> 12) & 15) >= 8) return uint(min(4095.0f, max(0.0f, round(color.r))));
        return eightBit(color.r) | eightBit(color.g) << 8 | eightBit(color.b) << 16 | eightBit(color.a) << 24;
    }

    uint narrowed(uint value, uint bits, int threshold) {
        uint dropped = 8 - bits, step = value >> dropped;
        if (threshold < 0 || step >= (1u << bits) - 1) return step;
        return int(((value & ((1u << dropped) - 1)) * 16) >> dropped) > threshold ? step + 1 : step;
    }

    uint colorOfWord(uint word, uint visual, uint buffer) {
        switch (visual) {
        case 0: {
            uint pixel = (word >> (4 * buffer)) & 15;
            return (pixel >> 3) * 255 | (((pixel >> 1) & 3) * 0x55) << 8 | ((pixel & 1) * 255) << 16;
        }
        case 1: {
            uint pixel = (word >> (8 * buffer)) & 255, r = pixel >> 5, b = (pixel >> 3) & 3, g = pixel & 7;
            return (r << 5 | r << 2 | r >> 1) | (g << 5 | g << 2 | g >> 1) << 8 | (b * 0x55) << 16;
        }
        case 2: {
            uint pixel = (word >> (12 * buffer)) & 0xfff;
            return (pixel & 15) * 0x11 | (((pixel >> 4) & 15) * 0x11) << 8 | ((pixel >> 8) * 0x11) << 16;
        }
        default: return word & 0xffffff;
        }
    }

    uint blendTerm(uint value, uint code, uint other, uint alpha) {
        switch (code) {
        case 0: return 0;
        case 2: return value * other;
        case 3: return value * (255 - other);
        case 4: return value * alpha;
        case 5: return value * (255 - alpha);
        default: return value * 255;
        }
    }

    constant int ditherThresholds[16] = { 0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5 };

    uint gr2Finished(uint style, uint color, uint word, int x, int y) {
        uint visual = (style >> 12) & 15, auxiliaryMask = (style >> 16) & 15;
        if ((style & 2) != 0) {
            uint there = colorOfWord(word, visual, (style >> 3) & 1), alpha = color >> 24, result = 0;
            for (uint shift = 0; shift < 24; shift += 8) {
                uint s = (color >> shift) & 255, d = (there >> shift) & 255;
                uint sum = blendTerm(s, (style >> 4) & 15, d, alpha) + blendTerm(d, (style >> 8) & 15, s, alpha);
                result |= min(255u, (sum + 127) / 255) << shift;
            }
            color = result;
        }
        int threshold = (style & 4) != 0 ? ditherThresholds[(y & 3) * 4 + (x & 3)] : -1;
        uint r = color & 255, g = (color >> 8) & 255, b = (color >> 16) & 255;
        switch (visual) {
        case 8: return (color & 15) << 24;
        case 11: return ((auxiliaryMask & 12) != 0 ? (color << 2) & 12 : color & 3) << 24;
        case 9: return (color & 255) * 0x0101;
        case 10: return (color & 4095) * 0x1001;
        case 0: return (narrowed(r, 1, threshold) << 3 | narrowed(g, 2, threshold) << 1 | narrowed(b, 1, threshold)) * 0x11;
        case 1: return (narrowed(r, 3, threshold) << 5 | narrowed(b, 2, threshold) << 3 | narrowed(g, 3, threshold)) * 0x0101;
        case 2: return (narrowed(r, 4, threshold) | narrowed(g, 4, threshold) << 4 | narrowed(b, 4, threshold) << 8) * 0x1001;
        default: return color & 0xffffff;
        }
    }

    // Depth and stencil as in ExpressGraphicsDepthStyle; the words are its
    // shaderWords.
    bool compareDepth(uint function, int a, int b) {
        return ((function & 1) != 0 && a < b) || ((function & 2) != 0 && a == b) || ((function & 4) != 0 && a > b);
    }

    uint stencilled(device const uint *d, uint operation, uint word) {
        uint there = (word >> 20) & 15, result;
        switch (operation) {
        case 1: result = ~there & 15; break;
        case 2: result = 0; break;
        case 3: result = d[3]; break;
        case 4: result = min(there + 1, 15u); break;
        case 5: result = there == 0 ? 0 : there - 1; break;
        default: result = there;
        }
        return (word & ~(d[9] << 20)) | (result & d[9]) << 20;
    }

    bool gr2Passes(device const uint *d, float depth, thread uint &word) {
        int fresh = int(floor(depth));
        if ((d[0] & 16) != 0) word = stencilled(d, 3, word);
        if ((d[0] & 8) != 0) word = (word & ~d[2]) | (uint(fresh) & d[2]);
        bool stencil = (d[0] & 2) != 0;
        if (stencil && !compareDepth(d[4], int(d[3] & d[5]), int((word >> 20) & d[5]))) {
            word = stencilled(d, d[6], word);
            return false;
        }
        if ((d[0] & 1) != 0) {
            int there = (d[0] & 32) != 0 ? int(word & 0xfffff) : int(word << 8) >> 8;
            if (!compareDepth(d[1], fresh, there)) {
                if (stencil) word = stencilled(d, d[7], word);
                return false;
            }
            word = (word & ~d[2]) | (uint(fresh) & d[2]);
        }
        if (stencil) word = stencilled(d, d[8], word);
        return true;
    }

    bool stippleAllows(device const uint *stipple, int step) {
        return ((stipple[0] >> uint(((int(stipple[2]) + step) / int(stipple[1])) & 15)) & 1) != 0;
    }

    // Image and tile pixels to planes, by the window system's plane mode.
    uint imagePlanes(int conversion, uint pixel, uint constantSource) {
        switch (conversion) {
        case 0: return pixel & 0xffffff;
        case 1: return (pixel & 15) << 24;
        case 2: return ((pixel << 2) & 12) << 24;
        case 3: return (pixel & 3) << 24;
        case 4: {
            uint twelve = ((pixel >> 4) & 15) | (((pixel >> 12) & 15) << 4) | (((pixel >> 20) & 15) << 8);
            return twelve | twelve << 12;
        }
        default: return constantSource;
        }
    }

    uint packedPixel(device const uint *words, int slot, int pixelsPerWord) {
        uint word = words[slot / pixelsPerWord];
        if (pixelsPerWord == 1) return word;
        uint bits = 32 / uint(pixelsPerWord);
        return (word >> (32 - bits * uint(slot % pixelsPerWord + 1))) & ((1u << bits) - 1);
    }

    bool isVisible(device const uint *clip, int x, int y, uint pixel) {
        if (clip[0] == 1) return (pixel >> 28) == clip[1];
        uint containing = 0;
        for (uint piece = 0; piece < clip[1]; ++piece) {
            device const uint *box = clip + 2 + piece * 4;
            if (x >= int(box[0]) && y >= int(box[1]) && x < int(box[2]) && y < int(box[3])) ++containing;
        }
        return (containing & 1) != 0;
    }

    // Whether the record covers the pixel; may replace the source word.
    bool covers(device const Record &r, device const uint *data, int x, int y, thread uint &source) {
        switch (r.kind) {
        case 0: return true;
        case 1: {
            device const float *v = (device const float *)(data + r.data);
            float center = float(y) + 0.5f, left = INFINITY, right = -INFINITY;
            for (int i = 0; i < r.p[0]; ++i) {
                int j = i + 1 == r.p[0] ? 0 : i + 1;
                // From the lower end, as the software path.
                bool rises = v[i * 2 + 1] <= v[j * 2 + 1];
                device const float *a = v + (rises ? i : j) * 2, *b = v + (rises ? j : i) * 2;
                float ax = a[0], ay = a[1], bx = b[0], by = b[1];
                if (ay == by || center < ay || center >= by) continue;
                float crossing = ax + (center - ay) * (bx - ax) / (by - ay);
                left = min(left, crossing); right = max(right, crossing);
            }
            return left < right && x >= int(ceil(left - 0.5f)) && x < int(ceil(right - 0.5f));
        }
        case 2: {
            device const float *v = (device const float *)(data + r.data);
            float center = float(y) + 0.5f;
            float crossing[3];
            float4 colors[3];
            int count = 0;
            for (int i = 0; i < 3; ++i) {
                device const float *a = v + i * 6, *b = v + (i == 2 ? 0 : i + 1) * 6;
                if (a[1] > b[1]) { device const float *higher = a; a = b; b = higher; }
                if (a[1] == b[1] || center < a[1] || center >= b[1]) continue;
                float t = (center - a[1]) / (b[1] - a[1]);
                float4 p = float4(a[2], a[3], a[4], a[5]), q = float4(b[2], b[3], b[4], b[5]);
                crossing[count] = a[0] + (b[0] - a[0]) * t;
                colors[count++] = p + (q - p) * t;
            }
            if (count != 2) return false;
            int first = crossing[0] <= crossing[1] ? 0 : 1;
            float left = crossing[first], right = crossing[1 - first];
            if (!(left < right) || x < int(ceil(left - 0.5f)) || x >= int(ceil(right - 0.5f))) return false;
            float t = (float(x) + 0.5f - left) / (right - left);
            source = packedColor(r.style, colors[first] + (colors[1 - first] - colors[first]) * t);
            return true;
        }
        case 3: {
            // The software path's steps, solved for this pixel.
            int dx = r.p[2] - r.p[0], dy = r.p[3] - r.p[1];
            int count = max(abs(dx), abs(dy));
            bool alongX = abs(dx) == count;
            int step = alongX ? (dx < 0 ? r.p[0] - x : x - r.p[0]) : (dy < 0 ? r.p[1] - y : y - r.p[1]);
            if (step < 0 || step > count) return false;
            float t = count == 0 ? 0.0f : float(step) / float(count);
            int across = alongX ? y - (r.p[1] + int(round(float(dy) * t))) : x - (r.p[0] + int(round(float(dx) * t)));
            if (across < -((r.p[5] - 1) / 2) || across > r.p[5] / 2) return false;
            if (r.p[6] != 0 && !stippleAllows(data + r.data + 8, step)) return false;
            if (r.p[4] != 0) {
                device const float *c = (device const float *)(data + r.data);
                float4 from = float4(c[0], c[1], c[2], c[3]), to = float4(c[4], c[5], c[6], c[7]);
                source = packedColor(r.style, from + (to - from) * t);
            }
            return true;
        }
        case 4: {
            // Integer midpoint walk with y down, solved for this pixel.
            int row = 1023 - y;
            int dx = r.p[2] - r.p[0], dy = r.p[3] - r.p[1];
            int alongX = dx < 0 ? r.p[0] - x : x - r.p[0], alongY = dy < 0 ? r.p[1] - row : row - r.p[1];
            uint longer = uint(max(abs(dx), abs(dy))), shorter = uint(min(abs(dx), abs(dy)));
            int step = abs(dx) >= abs(dy) ? alongX : alongY, side = abs(dx) >= abs(dy) ? alongY : alongX;
            if (step < 0 || side < 0 || uint(step) > longer || (uint(step) == longer && r.p[4] == 0)) return false;
            if (longer == 0) return side == 0;
            return uint(side) == (2 * uint(step) * shorter + longer - 1) / (2 * longer);
        }
        case 5: {
            int column = x - r.p[0], row = (y - r.p[1]) * r.p[3];
            if (r.p[4] != 0) column &= 31;
            return (data[r.data + uint(row * r.p[2] + column / 32)] & (0x80000000u >> uint(column % 32))) != 0;
        }
        case 6: {
            int row = 1023 - y;
            int column = ((x - r.p[0]) % r.p[2] + r.p[2]) % r.p[2];
            row = ((row - r.p[1]) % r.p[3] + r.p[3]) % r.p[3];
            int slot = row * r.p[5] * r.p[4] + column;
            uint pixel = slot / r.p[4] < r.p[6] ? packedPixel(data + r.data, slot, r.p[4]) : 0;
            if (r.p[7] >= 6) {
                if (pixel != 0) return true;
                source = uint(r.p[8]);
                return r.p[7] == 7;
            }
            source = imagePlanes(r.p[7], pixel, r.source);
            return true;
        }
        case 7: {
            int slot = r.p[3] + x - r.p[0];
            uint pixel = slot / r.p[2] < r.p[4] ? packedPixel(data + r.data, slot, r.p[2]) : 0;
            source = imagePlanes(r.p[5], pixel, r.source);
            return true;
        }
        case 9: {
            // Coverage along the shorter side, through alpha or an index.
            device const float *c = (device const float *)(data + r.data), *e = c + 11;
            float dx = e[2] - e[0], dy = e[3] - e[1];
            bool alongX = abs(dx) >= abs(dy);
            float length = alongX ? dx : dy, slope = alongX ? dy : dx;
            if (length == 0.0f) return false;
            float along = float(alongX ? x : y) + 0.5f - (alongX ? e[0] : e[1]), t = along / length;
            if (!(t >= 0.0f && t < 1.0f) || !stippleAllows(data + r.data + 8, int(abs(along)))) return false;
            float distance = abs(float(alongX ? y : x) + 0.5f - ((alongX ? e[1] : e[0]) + slope * t));
            float coverage = min(1.0f, max(0.0f, float(r.p[0]) * 0.5f + 0.5f - distance));
            if (coverage <= 0.0f) return false;
            float4 from = float4(c[0], c[1], c[2], c[3]), to = float4(c[4], c[5], c[6], c[7]);
            float4 color = from + (to - from) * t;
            if (((r.style >> 12) & 15) >= 8) color.r = floor(color.r / 16.0f) * 16.0f + floor(coverage * 15.0f + 0.5f);
            else color.a *= coverage;
            source = packedColor(r.style, color);
            return true;
        }
        default:
            source = data[r.data + uint(x - r.left)];
            return true;
        }
    }

    kernel void gr2Draw(device uint *pixels [[buffer(0)]], device const Record *records [[buffer(1)]],
                        device const uint *data [[buffer(2)]], device const uint *entries [[buffer(3)]],
                        device const uint *tiles [[buffer(4)]], device uchar *painted [[buffer(5)]],
                        device uint *depths [[buffer(6)]], uint thread_index [[thread_position_in_grid]]) {
        device const uint *tile = tiles + (thread_index / 1024) * 3;
        int x = int(tile[0] % 40 * 32 + thread_index % 32), y = int(tile[0] / 40 * 32 + (thread_index % 1024) / 32);
        uint index = uint(y) * 1280 + uint(x), pixel = pixels[index], depth = 0;
        bool usesDepth = false;
        for (uint entry = 0; entry < tile[2]; ++entry) {
            device const Record &r = records[entries[tile[1] + entry]];
            if (x < r.left || x >= r.right || y < r.bottom || y >= r.top) continue;
            uint source = r.source;
            if (!covers(r, data, x, y, source)) continue;
            if (r.clip != ~0u && !isVisible(data + r.clip, x, y, pixel)) continue;
            if (r.stipple != ~0u) {
                device const uint *stipple = data + r.stipple;
                uint row = uint(y - int(stipple[1])) & 31, column = uint(x - int(stipple[0])) & 31;
                if ((stipple[2 + row] & (0x80000000u >> column)) == 0) continue;
            }
            if (r.depthStyle != ~0u) {
                if (!usesDepth) { depth = depths[index]; usesDepth = true; }
                device const uint *d = data + r.depthStyle;
                float at = r.plane[2] + (float(x) + 0.5f - r.plane[0]) * r.plane[3] + (float(y) + 0.5f - r.plane[1]) * r.plane[4];
                if (!gr2Passes(d, min(r.plane[6], max(r.plane[5], at)), depth)) continue;
                if ((d[0] & 4) != 0) {
                    uint planes = r.style != 0 ? gr2Finished(r.style, source, depth, x, y) : source;
                    depth = (depth & ~d[2]) | (combine(r.operation, planes, depth) & d[2]);
                }
            }
            if (r.style != 0) source = gr2Finished(r.style, source, pixel, x, y);
            pixel = (pixel & ~r.writeMask) | (combine(r.operation, source, pixel) & r.writeMask);
            if ((r.writeMask & 0xffffff) != 0) painted[index] = 1;
        }
        pixels[index] = pixel;
        if (usesDepth) depths[index] = depth;
    }

    // Source x, y; destination x, y; width, height; write mask.
    kernel void gr2CopyOut(device const uint *pixels [[buffer(0)]], device uint *scratch [[buffer(1)]],
                           constant uint *a [[buffer(2)]], uint2 at [[thread_position_in_grid]]) {
        scratch[at.y * a[4] + at.x] = pixels[(a[1] + at.y) * 1280 + a[0] + at.x];
    }

    kernel void gr2CopyIn(device uint *pixels [[buffer(0)]], device const uint *scratch [[buffer(1)]],
                          constant uint *a [[buffer(2)]], device uchar *painted [[buffer(3)]],
                          uint2 at [[thread_position_in_grid]]) {
        uint index = (a[3] + at.y) * 1280 + a[2] + at.x;
        pixels[index] = (pixels[index] & ~a[6]) | (scratch[at.y * a[4] + at.x] & a[6]);
        if ((a[6] & 0xffffff) != 0) painted[index] = 1;
    }
    """
}

// MARK: Saved states

extension ExpressGraphicsMetalRenderer {
    func transferState(_ state: MachineState) {
        _ = finishedPixelWords() // Nothing is under way after this.
        let count = Self.width * Self.height
        state.memory("pixels", pixelBuffer.contents().assumingMemoryBound(to: UInt32.self), count: count)
        if depthBuffer.length >= count * 4 { state.memory("depths", depthBuffer.contents().assumingMemoryBound(to: UInt32.self), count: count) }
        if state.isLoading { memset(paintedBuffer.contents(), 1, paintedBuffer.length) }
    }
}
