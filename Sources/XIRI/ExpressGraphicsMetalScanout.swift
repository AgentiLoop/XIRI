// ExpressGraphicsMetalScanout.swift — GPU composition of the XS24 display.
// Under the board lock the frame is submitted behind all guest drawing on the
// renderer's queue, so it is coherent without a copy; the lock is released
// before the GPU has finished. Software-drawn pixels are copied instead.
import Foundation
import Metal

public final class ExpressGraphicsMetalScanout {
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let input: MTLBuffer
    private let state: MTLBuffer
    private let output: MTLBuffer
    private let lock = NSLock()
    private static let pixelCount = ExpressGraphics.screenWidth * ExpressGraphics.screenHeight
    private static let tableBase = 41984

    public init?() {
        guard let context = ExpressGraphicsMetalContext.shared, case let device = context.device,
              let library = try? device.makeLibrary(source: Self.shader, options: nil),
              let function = library.makeFunction(name: "xs24Scanout"),
              let pipeline = try? device.makeComputePipelineState(function: function),
              let input = device.makeBuffer(length: Self.pixelCount * 4, options: .storageModeShared),
              let output = device.makeBuffer(length: Self.pixelCount * 4, options: .storageModeShared),
              let state = device.makeBuffer(length: (Self.tableBase + 0x8000) * 4, options: .storageModeShared)
        else { return nil }
        self.queue = context.queue
        self.pipeline = pipeline
        self.input = input
        self.output = output
        self.state = state
    }

    /// Returns nil on GPU failure so the caller can use the software renderer.
    public func render(_ graphics: ExpressGraphics) -> [UInt32]? {
        lock.lock(); defer { lock.unlock() }
        return autoreleasepool {
            graphics.displayStateLock.lock()
            var boardIsLocked = true
            defer { if boardIsLocked { graphics.displayStateLock.unlock() } }
            let pixels = capture(graphics)
            guard let command = queue.makeCommandBuffer(), let encoder = command.makeComputeCommandEncoder() else { return nil }
            encoder.setComputePipelineState(pipeline)
            encoder.setBuffer(pixels, offset: 0, index: 0)
            encoder.setBuffer(state, offset: 0, index: 1)
            encoder.setBuffer(output, offset: 0, index: 2)
            let groupWidth = min(256, pipeline.maxTotalThreadsPerThreadgroup)
            encoder.dispatchThreads(MTLSize(width: Self.pixelCount, height: 1, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: groupWidth, height: 1, depth: 1))
            encoder.endEncoding()
            command.commit()
            graphics.displayStateLock.unlock()
            boardIsLocked = false
            command.waitUntilCompleted()
            guard command.status == .completed else { return nil }
            return Array(UnsafeBufferPointer(start: output.contents().assumingMemoryBound(to: UInt32.self), count: Self.pixelCount))
        }
    }

    /// Called with the board locked. Returns the buffer to read pixels from.
    private func capture(_ graphics: ExpressGraphics) -> MTLBuffer {
        let pixels: MTLBuffer
        if let renderer = graphics.frameBuffer.renderer {
            renderer.submit()
            pixels = renderer.pixelBuffer
        } else {
            graphics.frameBuffer.pixelWords.withUnsafeBytes { bytes in
                input.contents().copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
            }
            pixels = input
        }
        let words = state.contents().assumingMemoryBound(to: UInt32.self)
        let controller = graphics.videoTimingController
        words[0] = !graphics.videoControllerResetAsserted && controller.systemControl & 4 != 0 ? 1 : 0
        words[1] = UInt32(controller.systemControl)
        words[2] = UInt32(controller.sixteenBitInternalRegister(at: 0x40))
        words[3] = UInt32(controller.sixteenBitInternalRegister(at: 0x20))
        let left = Int32(controller.sixteenBitInternalRegister(at: 0x22))
            - (controller.sixteenBitInternalRegister(at: 0) == 0x800 ? Int32(ExpressGraphics.cursorHorizontalOffsetWithStandardTiming) : 0)
        words[4] = UInt32(bitPattern: left)
        words[5] = UInt32(bitPattern: Int32(controller.sixteenBitInternalRegister(at: 0x24)) - Int32(ExpressGraphics.cursorVerticalOffset))
        for channel in 0..<3 {
            words[6 + channel] = UInt32(graphics.colorChannels[channel].readMask)
            for level in 0..<256 { words[192 + channel * 256 + level] = UInt32(graphics.colorChannels[channel].paletteMemory[level]) }
        }
        for mapper in 0..<5 {
            let mapping = graphics.colorMappingControllers[mapper]
            for mode in 0..<32 { words[16 + mapper * 32 + mode] = mapping.displayModes[mode] }
            words[176 + mapper] = UInt32(mapping.miscellaneousRegisters[0]) << 16
                | UInt32(mapping.miscellaneousRegisters[1]) << 8 | UInt32(mapping.miscellaneousRegisters[2])
            mapping.colorLookupTable.withUnsafeBytes { bytes in
                UnsafeMutableRawPointer(words + 1024 + mapper * 8192).copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
            }
        }
        for address in 0..<0x8000 { words[Self.tableBase + address] = UInt32(controller.tableMemory[address]) }
        return pixels
    }

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    uint tableWord(device const uint *s, uint address) {
        return (s[41984 + (address & 32767)] << 8) | s[41984 + ((address + 1) & 32767)];
    }
    uint pixelColor(uint mode, uint pixel, device const uint *palette, uint blackout) {
        uint aux = (pixel >> 24) & 15, popup = aux >> 2;
        if (((mode >> 5) & 3) != 0 && popup != 0) return palette[0x1c00 + (mode & 31) * 16 + popup];
        uint overlay = aux & ((mode >> 20) & 15);
        if (overlay != 0) return palette[0x1c00 + ((mode >> 9) & 31) * 16 + overlay];
        uint planes = (mode >> 24) & 7;
        uint depth = planes < 2 ? 4 : planes < 4 ? 8 : 12;
        uint bits = ((planes < 6 && (planes & 1)) ? pixel >> depth : pixel) & 4095;
        uint display = (mode >> 16) & 3;
        if (display == 3) return blackout;
        if (display != 1) {
            if (planes < 2) return palette[(mode >> 27) * 256 + (bits & 15)];
            if (planes < 4) return palette[(mode >> 27) * 256 + (bits & 255)];
            return palette[bits];
        }
        if (planes < 2) return (((bits >> 3) & 1) * 255 << 16) | (((bits >> 1) & 3) * 85 << 8) | ((bits & 1) * 255);
        if (planes < 4) {
            uint r = (bits >> 5) & 7, b = (bits >> 3) & 3, g = bits & 7;
            return ((r << 5 | r << 2 | r >> 1) << 16) | ((g << 5 | g << 2 | g >> 1) << 8) | b * 85;
        }
        if (planes < 6) return ((bits & 15) * 17 << 16) | (((bits >> 4) & 15) * 17 << 8) | (((bits >> 8) & 15) * 17);
        return ((pixel & 255) << 16) | (pixel & 0xff00) | ((pixel >> 16) & 255);
    }
    kernel void xs24Scanout(device const uint *pixels [[buffer(0)]], device const uint *s [[buffer(1)]],
                            device uint *out [[buffer(2)]], uint index [[thread_position_in_grid]]) {
        if (index >= 1280 * 1024) return;
        if (!s[0]) { out[index] = 0xff000000; return; }
        uint x = index % 1280, y = index / 1280, mapper = x % 5, id = 0;
        if (s[2] != 0) {
            uint line = tableWord(s, s[2] + y * 2);
            uint count = clamp(tableWord(s, line), 1u, 64u), start = 0;
            for (uint run = 0; run < count && x >= start; ++run) {
                id = tableWord(s, line + 2 + run * 2) & 31;
                if (run + 1 < count) start = max(tableWord(s, line + 4 + run * 2) >> 5, start + 1);
            }
        }
        device const uint *palette = s + 1024 + mapper * 8192;
        uint color = pixelColor(s[16 + mapper * 32 + id], pixels[(1023 - y) * 1280 + x], palette, s[176 + mapper]);
        int cx = int(x) - as_type<int>(s[4]), cy = int(y) - as_type<int>(s[5]);
        if ((s[1] & 0x30) == 0x30 && cx >= 0 && cx < 32 && cy >= 0 && cy < 32) {
            uint word = uint(cy) * 2 + uint(cx) / 16, bit = 15 - uint(cx) % 16;
            uint value = ((tableWord(s, s[3] + word * 2) >> bit) & 1)
                | (((tableWord(s, s[3] + (64 + word) * 2) >> bit) & 1) << 1);
            if (value != 0) color = palette[0x1c00 + value];
        }
        out[index] = 0xff000000 | (s[192 + ((color >> 16) & s[6])] << 16)
            | (s[448 + (((color >> 8) & 255) & s[7])] << 8) | s[704 + ((color & 255) & s[8])];
    }
    """
}
