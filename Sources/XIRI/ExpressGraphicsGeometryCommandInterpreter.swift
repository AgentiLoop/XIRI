// ExpressGraphicsGeometryCommandInterpreter.swift
// The IRIS GL and OpenGL commands a graphics program's library sends through
// the GR2 command FIFO. On the board the HQ2 hands them to the GE7 geometry
// engines, which transform, clip and light vertices and feed the RE3 raster
// engine. None of that microcode runs here: this file transforms, clips and
// lights vertices in plain arithmetic, then records primitives for the Metal
// renderer or, without one, writes the pixels itself. Both give the same pixels.
// Command numbers, word counts, argument meanings, the modifier bits of a FIFO
// word index, the window and clip list format and the readback mailbox:
// techomancer/gr2 HQ2.h ("OpenGL tokens", "IRIS GL tokens") and
// techomancer/iris iris-gr2 gl.rs (both BSD-3-Clause). Facts only, no code
// copied. Those references describe IRIX 6.5 and mark many details as
// inferred. IRIX 5.3's IRIS GL library was seen here to send the same numbers
// (showmap), plus three commands the references do not list (0x015, 0x019,
// 0x034), whose words are kept without effect. Not validated on Indigo
// hardware.
// Modelled: matrices, viewport, scissor, window clip list, colour and colour
// index, clear, points, lines, triangles, quadrilaterals and convex polygons
// with flat or smooth colour, clipping to the view volume, back-face culling,
// polygon stipples, screen boxes, character bitmaps, and the position, colour
// and pixel readbacks.
// Not modelled: lighting, fog, depth and stencil (an XS24 has no Z-buffer),
// blending, textures, line stipples, wide and antialiased lines, pixel rectangles.
// Their state commands are accepted and kept; primitives draw without them.
// Sampling rules (pixel centres, half-open spans, integer line stepping) are
// model choices in the manner of the references.

struct ExpressGraphicsGeometryCommandInterpreter {
    enum Outcome {
        case notAGeometryCommand
        case accepted
        case rejected
        /// Words for the board's shared memory, and whether the program now
        /// waits for finish flag 3.
        case completed(sharedMemoryWords: [(wordIndex: Int, value: UInt32)], raisesFinishFlagThree: Bool)
    }

    // MARK: FIFO word index fields

    static let entryMask: UInt32 = 0x1ff
    static let useVertexRoutineBit: UInt32 = 0x200
    static let loadVertexRoutineBit: UInt32 = 0x400
    static let integerDataBit: UInt32 = 0x4000
    static let dataEntry: UInt32 = 0x1df
    /// Bits 13...11: 1 x, y, z; 2 x, y; 3 red, green, blue; 4 with alpha;
    /// 5 one packed colour; 6 one colour index.
    static func inputConversion(of fifoWordIndex: UInt32) -> UInt32 { (fifoWordIndex >> 11) & 7 }

    /// Where readbacks are left in shared memory, in words.
    static let readbackMailboxSharedMemoryWord = 0x4022

    struct ReceivedWord {
        let value: UInt32
        let isInteger: Bool
        var number: Float { isInteger ? Float(Int32(bitPattern: value)) : Float(bitPattern: value) }
        var integer: Int { Int(Int32(bitPattern: value)) }
    }

    // MARK: Rendering context state

    struct ClipVertex {
        var x: Float, y: Float, z: Float, w: Float
        var red: Float, green: Float, blue: Float
    }

    struct WindowVertex {
        var x: Float, y: Float
        var red: Float, green: Float, blue: Float
    }

    struct RenderingContext {
        struct Light {
            var diffuse = SIMD3<Float>(repeating: 0)
            var specular = SIMD3<Float>(repeating: 0)
            var position = SIMD4<Float>(0, 0, 1, 0)
            var next = -1
        }
        var normal = SIMD3<Float>(0, 0, 1)
        var lights = [Light](repeating: Light(), count: 8)
        var selectedLight = 0
        var lightParameters = [Int: Float]()
        var lightModel = [Int: Float]()
        var specularTable = [Float]()
        var tableTarget = 0
        var irisColorOverridesLighting = false

        // Window, from the kernel: screen coordinates with y up.
        var windowOriginX = 0, windowOriginY = 0
        var windowWidth = ExpressGraphicsFrameBuffer.width, windowHeight = ExpressGraphicsFrameBuffer.height
        var windowClippingIdentifier: UInt32 = 0
        var windowIsObscured = false
        var visiblePieceCount = 0
        /// Left, bottom, right and top; right and top exclusive.
        var visiblePieces = [(left: Int, bottom: Int, right: Int, top: Int)]()

        /// 4 twenty-four bit colour, 2 twelve-bit, 1 eight-bit, 0 four-bit;
        /// 9 and 10 eight- and twelve-bit colour index; 8 and 11 the overlay
        /// and popup planes.
        var visualType: UInt32 = 4
        var colorPlaneWriteMasksBySwapState: [UInt32] = [0x00ff_ffff, 0x00ff_ffff]
        var swapState = 0
        var auxiliaryPlaneWriteMask: UInt32 = 0
        var logicOperation: UInt32 = 3

        var red: Float = 1, green: Float = 1, blue: Float = 1
        var colorIndex: Float = 0

        /// Row-vector matrices as sent: sixteen words, translation in 12...14.
        var modelViewMatrix = RenderingContext.identityMatrix
        var projectionMatrix = RenderingContext.identityMatrix
        var combinedMatrix = RenderingContext.identityMatrix
        var combinedMatrixIsCurrent = true
        var viewportLeft: Float = 0, viewportRight = Float(ExpressGraphicsFrameBuffer.width - 1)
        var viewportBottom: Float = 0, viewportTop = Float(ExpressGraphicsFrameBuffer.height - 1)
        /// Window relative, inclusive; 0, 0, 0x7ff, 0x7ff is off.
        var scissorLeft = 0, scissorBottom = 0, scissorRight = 0x7ff, scissorTop = 0x7ff

        var shadesSmoothly = true
        var cullsFrontFaces = false, cullsBackFaces = false
        var frontFacesAreCounterClockwise = true
        /// 1 filled, 2 points, 3 outlines.
        var polygonMode: UInt32 = 1
        var polygonStippleEnabled = false
        var polygonStippleRows = [UInt32](repeating: .max, count: 32)

        var vertexRoutine: UInt32 = 0
        var assembledVertices = [ClipVertex]()
        var stripVertexCount = 0
        var penPosition: ClipVertex?
        /// Window relative; nil when the position was clipped away.
        var characterPosition: (x: Int, y: Int)? = (0, 0)
        var characterRow = 0
        var characterRowHeader: (width: Int, height: Int, originX: Int, originY: Int, wordCount: Int)?
        var characterRowWord = 0

        /// The last words of every state command that has no effect here.
        var keptStateWords = [UInt32: [UInt32]]()

        static let identityMatrix: [Float] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]

        var isColorIndexVisual: Bool { visualType >= 8 }
    }

    private(set) var context = RenderingContext()
    private(set) var currentContextIdentifier: UInt32 = 0
    private var parkedContexts = [UInt32: RenderingContext]()

    private(set) var completedCommandCounts = [UInt32: Int]()
    /// Fixed commands that lost their remaining words to another command.
    private(set) var abandonedCommandCount = 0
    private(set) var drawnPrimitiveCount = 0

    private var pendingCommandIndex: UInt32?
    private var pendingCommandTotalWordCount = 0
    private var pendingWords = [ReceivedWord]()
    private var portIndex: UInt32?
    private var portWords = [ReceivedWord]()

    private struct PixelDMAWrite {
        let x: Int, y: Int, width: Int, height: Int, wordsPerRow: Int
        var receivedWordCount = 0
    }
    private var pixelDMAWrite: PixelDMAWrite?

    /// nil without a transfer; true only after its last word. The 0x0b5
    /// protocol in HQ2.h sends the top row first, in window coordinates.
    mutating func receiveDMAWord(_ word: UInt32, frameBuffer: inout ExpressGraphicsFrameBuffer) -> Bool? {
        guard var transfer = pixelDMAWrite else { return nil }
        let row = transfer.receivedWordCount / transfer.wordsPerRow
        let column = transfer.receivedWordCount % transfer.wordsPerRow
        let x = context.windowOriginX + transfer.x + column
        let y = context.windowOriginY + transfer.y + transfer.height - 1 - row
        if column < transfer.width {
            let red = context.isColorIndexVisual ? Float(word & 0xfff) : Float(word & 0xff) / 255
            drawPixel(x: x, y: y, red: red, green: Float((word >> 8) & 0xff) / 255,
                      blue: Float((word >> 16) & 0xff) / 255, frameBuffer: &frameBuffer)
        }
        transfer.receivedWordCount += 1
        let completed = transfer.receivedWordCount == transfer.height * transfer.wordsPerRow
        pixelDMAWrite = completed ? nil : transfer
        frameBuffer.noteChange()
        if completed { drawnPrimitiveCount += 1 }
        return completed
    }

    /// True while data words belong to a command of this interpreter.
    var isWaitingForDataWords: Bool {
        pendingCommandIndex != nil || (portIndex.map { $0 & Self.entryMask == 0x080 } == true && portWords.count == 1)
    }

    // MARK: Contexts

    /// The kernel gives the pipe to another rendering context. State 0 is a
    /// new context, which starts from the defaults. The kernel is told that
    /// there is no state to save, so each context's state is kept here.
    mutating func switchContext(identifier: UInt32, state: UInt32) {
        abandonPendingCommand()
        portIndex = nil
        parkedContexts[currentContextIdentifier] = context
        context = state == 0 ? RenderingContext() : parkedContexts[identifier] ?? RenderingContext()
        currentContextIdentifier = identifier
    }

    mutating func abandonPendingCommand() {
        if pendingCommandIndex != nil { abandonedCommandCount += 1 }
        pendingCommandIndex = nil
        pendingWords.removeAll(keepingCapacity: true)
    }

    // MARK: Word counts

    /// Commands whose words all arrive at their own FIFO word.
    static func portWordCount(fifoWordIndex: UInt32) -> Int? {
        let entry = fifoWordIndex & entryMask
        let conversion = inputConversion(of: fifoWordIndex)
        let hasModifiers = fifoWordIndex & ~entryMask != 0
        let coordinateCount = conversion == 1 ? 3 : conversion == 2 ? 2 : 4
        switch entry {
        case 0x063, 0x045:
            return fifoWordIndex & (useVertexRoutineBit | loadVertexRoutineBit) != 0 || conversion != 0 ? coordinateCount : nil
        case 0x05d: return conversion != 0 ? coordinateCount : hasModifiers ? nil : 4
        case 0x066: return conversion != 0 ? coordinateCount : nil
        case 0x030, 0x0fe: return conversion == 6 ? 1 : nil
        case 0x113: return conversion == 3 ? 3 : conversion == 4 ? 4 : 1
        case 0x182: return hasModifiers ? (conversion == 3 ? 3 : conversion == 4 ? 4 : 1) : nil
        default: break
        }
        guard !hasModifiers else { return nil }
        switch entry {
        case 0x036, 0x037, 0x038, 0x03a: return 16
        case 0x039: return 9
        case 0x035, 0x10d: return 3
        case 0x069: return 13
        case 0x06e: return 37
        case 0x06a, 0x06d: return 21
        case 0x080, 0x085: return 2
        case 0x07a, 0x07b, 0x07f: return 4
        case 0x075, 0x076...0x07e, 0x081, 0x084, 0x0e5, 0x101, 0x102, 0x109: return 3
        case 0x028: return 6
        case 0x074, 0x086: return 1
        default: return nil
        }
    }

    /// Commands with a fixed number of words; the words after the first
    /// arrive at a data word or at the command's own FIFO word.
    static func fixedWordCount(fifoWordIndex: UInt32) -> Int? {
        let entry = fifoWordIndex & entryMask
        let modifiers = fifoWordIndex & ~entryMask
        if modifiers == loadVertexRoutineBit { return 1 }
        if fifoWordIndex == 0x402b { return 7 }
        // Integer and colour-index forms of a few commands.
        guard modifiers == 0 || modifiers == integerDataBit || [0x3104, 0x30a0, 0x70a0, 0x68a0].contains(fifoWordIndex)
        else { return nil }
        if modifiers == integerDataBit, ![0x034, 0x052, 0x053].contains(entry) { return nil }
        switch entry {
        case 0x003, 0x004, 0x005, 0x006, 0x009, 0x00a, 0x00d, 0x00e, 0x010, 0x011, 0x012, 0x013, 0x014, 0x015,
             0x018, 0x019, 0x01a, 0x01b, 0x01c, 0x01e, 0x020, 0x021, 0x022, 0x024, 0x026, 0x027,
             0x041, 0x042, 0x044, 0x04b, 0x05b, 0x068, 0x082, 0x083, 0x09e, 0x09f, 0x0a3, 0x0a7, 0x0a8,
             0x0bc, 0x0bd, 0x0cd, 0x0ce, 0x0cf, 0x0e2, 0x0e3, 0x0e6, 0x0f6, 0x108, 0x1a4, 0x1e7:
            return 1
        case 0x06f, 0x072: return 1
        case 0x070: return 3
        case 0x071: return 16
        case 0x073: return 2
        // The tokens that open and close a primitive.
        case 0x11d, 0x17c, 0x058, 0x0f0, 0x046, 0x0f3, 0x04c, 0x0f7,
             0x168, 0x057, 0x05a, 0x0f1, 0x04a, 0x0f4, 0x051, 0x0fc, 0x0fd:
            return 1
        case 0x008, 0x016, 0x017, 0x02e, 0x0a1, 0x0d4, 0x0db, 0x0e4, 0x10a, 0x10b, 0x10e: return 2
        case 0x025, 0x0bb, 0x0d0: return 3
        case 0x0a0: return modifiers == 0x6800 ? 3 : 6
        case 0x034, 0x03c, 0x052, 0x053, 0x104: return 4
        case 0x02f: return 5
        case 0x00f, 0x03b, 0x0ad, 0x0b5: return 7
        case 0x106: return 10
        case 0x1e5: return 15
        case 0x01f: return 33
        default: return nil
        }
    }

    // MARK: Receiving

    mutating func receive(fifoWordIndex: UInt32, value: UInt32, frameBuffer: inout ExpressGraphicsFrameBuffer) -> Outcome {
        let entry = fifoWordIndex & Self.entryMask
        let word = ReceivedWord(value: value, isInteger: fifoWordIndex & Self.integerDataBit != 0)
        if entry == Self.dataEntry || entry == 0 {
            if let pending = pendingCommandIndex {
                pendingWords.append(word)
                guard pendingWords.count == pendingCommandTotalWordCount else { return .accepted }
                return completePendingCommand(pending, frameBuffer: &frameBuffer)
            }
            // The value of a parameter pair may come as a data word.
            if let port = portIndex, port & Self.entryMask == 0x080, portWords.count == 1 {
                return receivePortWord(fifoWordIndex: port, word: word, frameBuffer: &frameBuffer)
            }
            return .notAGeometryCommand
        }
        if let pending = pendingCommandIndex, pending == fifoWordIndex {
            pendingWords.append(word)
            guard pendingWords.count == pendingCommandTotalWordCount else { return .accepted }
            return completePendingCommand(pending, frameBuffer: &frameBuffer)
        }
        if Self.portWordCount(fifoWordIndex: fifoWordIndex) != nil {
            abandonPendingCommand()
            return receivePortWord(fifoWordIndex: fifoWordIndex, word: word, frameBuffer: &frameBuffer)
        }
        guard let totalWordCount = Self.fixedWordCount(fifoWordIndex: fifoWordIndex) else {
            abandonPendingCommand()
            return .notAGeometryCommand
        }
        abandonPendingCommand()
        portIndex = nil
        pendingCommandIndex = fifoWordIndex
        pendingCommandTotalWordCount = totalWordCount
        pendingWords = [word]
        guard totalWordCount == 1 else { return .accepted }
        return completePendingCommand(fifoWordIndex, frameBuffer: &frameBuffer)
    }

    private mutating func receivePortWord(fifoWordIndex: UInt32, word: ReceivedWord,
                                          frameBuffer: inout ExpressGraphicsFrameBuffer) -> Outcome {
        guard let wordCount = Self.portWordCount(fifoWordIndex: fifoWordIndex) else { return .rejected }
        if portIndex != fifoWordIndex || portWords.count >= wordCount {
            portIndex = fifoWordIndex
            portWords.removeAll(keepingCapacity: true)
        }
        portWords.append(word)
        guard portWords.count == wordCount else { return .accepted }
        let words = portWords
        portWords.removeAll(keepingCapacity: true)
        completedCommandCounts[fifoWordIndex & Self.entryMask, default: 0] += 1
        executePort(fifoWordIndex: fifoWordIndex, words: words, frameBuffer: &frameBuffer)
        return .accepted
    }

    // MARK: Ports

    private mutating func executePort(fifoWordIndex: UInt32, words: [ReceivedWord],
                                      frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let entry = fifoWordIndex & Self.entryMask
        let conversion = Self.inputConversion(of: fifoWordIndex)
        func coordinates() -> (Float, Float, Float, Float) {
            switch conversion {
            case 1: return (words[0].number, words[1].number, words[2].number, 1)
            case 2: return (words[0].number, words[1].number, 0, 1)
            default: return (words[0].number, words[1].number, words[2].number, words[3].number)
            }
        }
        switch entry {
        case 0x035, 0x10d:
            context.normal = SIMD3(words[0].number, words[1].number, words[2].number)
            context.irisColorOverridesLighting = false
        case 0x080:
            let parameter = Int(words[0].number), value = words[1].number
            context.lightParameters[parameter] = value
            if parameter == 5 { context.selectedLight = min(7, max(0, Int(value))) }
            if parameter == 6 { context.lights[context.selectedLight].next = Int(value) }
            if parameter == 7 {
                context.tableTarget = Int(value)
                if context.tableTarget == 0 { context.specularTable.removeAll(keepingCapacity: true) }
            }
        case 0x085:
            context.lightModel[Int(words[0].number)] = words[1].number
        case 0x074:
            if context.tableTarget == 0, context.specularTable.count < 128 {
                context.specularTable.append(words[0].number)
            }
        case 0x07e, 0x101, 0x102:
            let color = SIMD3(words[0].number, words[1].number, words[2].number)
            if entry != 0x102 { context.lights[context.selectedLight].diffuse = color }
            if entry != 0x101 { context.lights[context.selectedLight].specular = color }
        case 0x07f:
            context.lights[context.selectedLight].position = SIMD4(words[0].number, words[1].number,
                                                                 words[2].number, words[3].number)
        case 0x036:
            context.combinedMatrix = words.map { Float(bitPattern: $0.value) }
            context.combinedMatrixIsCurrent = true
        case 0x037:
            context.modelViewMatrix = words.map { Float(bitPattern: $0.value) }
            context.combinedMatrixIsCurrent = false
        case 0x038:
            context.projectionMatrix = words.map { Float(bitPattern: $0.value) }
            context.combinedMatrixIsCurrent = false
        case 0x030, 0x0fe:
            context.colorIndex = words[0].number
        case 0x113, 0x182:
            // Integer components arrive scaled to 0...255.
            func component(_ word: ReceivedWord) -> Float { word.isInteger ? word.number / 255 : word.number }
            if conversion == 3 || conversion == 4 {
                (context.red, context.green, context.blue) = (component(words[0]), component(words[1]), component(words[2]))
            } else {
                // One packed word: IRIS GL keeps red in the low byte, OpenGL in the high one.
                let packed = words[0].value
                func byte(_ shift: UInt32) -> Float { Float((packed >> shift) & 0xff) / 255 }
                (context.red, context.green, context.blue) = entry == 0x113 ? (byte(0), byte(8), byte(16))
                                                                             : (byte(24), byte(16), byte(8))
            }
            let tracking = context.keptStateWords[0x081] ?? [0, 0, 0]
            context.irisColorOverridesLighting = entry == 0x113 && tracking[0] == 0
            if tracking[2] != 0 {
                let color = [context.red.bitPattern, context.green.bitPattern, context.blue.bitPattern]
                let token: UInt32
                switch tracking[0] {
                case 1: token = 0x076
                case 2, 5: token = 0x078
                case 3: token = 0x07a
                case 4: token = 0x07c
                default: token = 0
                }
                if token != 0 {
                    for face in 0...1 where tracking[1] == UInt32(face) || tracking[1] == 2 {
                        context.keptStateWords[token + UInt32(face)] = color
                        if tracking[0] == 5 { context.keptStateWords[0x07a + UInt32(face)] = color }
                    }
                }
            }
        case 0x063, 0x045:
            let (x, y, z, w) = coordinates()
            receiveVertex(transform(x, y, z, w), frameBuffer: &frameBuffer)
        case 0x05d:
            // A line from the pen to this point, which becomes the pen.
            let (x, y, z, w) = conversion == 0 ? (words[0].number, words[1].number, words[2].number, words[3].number)
                                               : coordinates()
            let vertex = transform(x, y, z, w)
            if let pen = context.penPosition { drawLine(from: pen, to: vertex, frameBuffer: &frameBuffer) }
            context.penPosition = vertex
        case 0x066:
            let (x, y, z, w) = coordinates()
            let vertex = transform(x, y, z, w)
            if Self.isInsideViewVolume(vertex), let position = windowVertex(of: vertex) {
                context.characterPosition = (Int(position.x.rounded(.down)) - context.windowOriginX,
                                             Int(position.y.rounded(.down)) - context.windowOriginY)
            } else {
                context.characterPosition = nil
            }
        case 0x069, 0x06a, 0x06d, 0x06e:
            drawCharacter(entry: entry, words: words.map { $0.value }, frameBuffer: &frameBuffer)
        default:
            // Normals, matrices and parameters of what is not modelled.
            context.keptStateWords[entry] = words.map { $0.value }
        }
    }

    // MARK: Fixed commands

    private mutating func completePendingCommand(_ fifoWordIndex: UInt32,
                                                 frameBuffer: inout ExpressGraphicsFrameBuffer) -> Outcome {
        let words = pendingWords
        pendingCommandIndex = nil
        pendingWords.removeAll(keepingCapacity: true)
        let entry = fifoWordIndex & Self.entryMask
        completedCommandCounts[entry, default: 0] += 1
        if fifoWordIndex & ~Self.entryMask == Self.loadVertexRoutineBit {
            // A new vertex routine: what was assembled so far is finished.
            finishAssembledPrimitive(frameBuffer: &frameBuffer)
            context.vertexRoutine = entry
            context.assembledVertices.removeAll(keepingCapacity: true)
            context.stripVertexCount = 0
            return .accepted
        }
        let mailbox = Self.readbackMailboxSharedMemoryWord
        switch entry {
        case 0x02b:
            // Captured IRIX 5.3 fragment: biased window coordinates, Z, then float RGBA.
            // XS24 has no depth buffer; blending remains unmodelled.
            drawPixel(x: context.windowOriginX + words[0].integer - 6144,
                      y: context.windowOriginY + words[1].integer - 6144,
                      red: words[3].number, green: words[4].number, blue: words[5].number,
                      frameBuffer: &frameBuffer)
            frameBuffer.noteChange()
            drawnPrimitiveCount += 1
        case 0x06f:
            context.characterRow = 0
            context.characterRowHeader = nil
            context.characterRowWord = 0
        case 0x070:
            // IRIX 5.3 gl_outcharmap streams large glyphs bottom row first.
            let width = Int(Int16(truncatingIfNeeded: words[0].value >> 16))
            let height = Int(Int16(truncatingIfNeeded: words[0].value))
            let count = words[2].integer
            context.characterRowHeader = nil
            context.characterRowWord = 0
            guard width > 0, height > 0, count >= (width + 31) / 32, count <= 1024 else { return .rejected }
            context.characterRowHeader = (width, height,
                Int(Int16(truncatingIfNeeded: words[1].value >> 16)),
                Int(Int16(truncatingIfNeeded: words[1].value)), count)
        case 0x071:
            guard let row = context.characterRowHeader else { return .rejected }
            if let renderer = frameBuffer.renderer {
                // The words that hold pixels, as one row of a bitmap.
                let drawn = words.prefix(max(0, row.wordCount - context.characterRowWord)).map { $0.value }
                if !drawn.isEmpty, context.characterRow < row.height, let position = context.characterPosition {
                    let rowLeft = context.windowOriginX + position.x - row.originX
                    let left = rowLeft + context.characterRowWord * 32
                    let y = context.windowOriginY + position.y - row.originY + context.characterRow
                    record(.bitmap, left: left, bottom: y, right: min(left + drawn.count * 32, rowLeft + row.width), top: y + 1,
                           red: context.isColorIndexVisual ? context.colorIndex : context.red,
                           green: context.green, blue: context.blue, data: drawn,
                           parameters: [Self.word(left), Self.word(y), UInt32(drawn.count), 1], renderer: renderer)
                }
                context.characterRowWord += words.count
                frameBuffer.noteChange()
                return .accepted
            }
            for word in words {
                let column = context.characterRowWord * 32
                if context.characterRowWord < row.wordCount, context.characterRow < row.height,
                   let position = context.characterPosition {
                    let left = context.windowOriginX + position.x - row.originX
                    let y = context.windowOriginY + position.y - row.originY + context.characterRow
                    let red = context.isColorIndexVisual ? context.colorIndex : context.red
                    for bit in 0..<32 where column + bit < row.width && word.value & (0x8000_0000 >> UInt32(bit)) != 0 {
                        drawPixel(x: left + column + bit, y: y, red: red,
                                  green: context.green, blue: context.blue, frameBuffer: &frameBuffer)
                    }
                }
                context.characterRowWord += 1
            }
            frameBuffer.noteChange()
        case 0x072:
            context.characterRow += 1
            context.characterRowHeader = nil
        case 0x073:
            if let position = context.characterPosition {
                context.characterPosition = (position.x + Int(Int16(truncatingIfNeeded: words[0].value >> 16)),
                                             position.y + Int(Int16(truncatingIfNeeded: words[0].value)))
            }
            context.characterRowHeader = nil
            drawnPrimitiveCount += 1
        case 0x0b5:
            // Captured System Tour path: one 32-bit ABGR pixel per word.
            // Other packing modes and nonzero flags remain unsupported.
            let width = words[2].integer, height = words[3].integer
            let wordsPerRow = words[4].integer
            guard pixelDMAWrite == nil, (1...ExpressGraphicsFrameBuffer.width).contains(width),
                  (1...ExpressGraphicsFrameBuffer.height).contains(height),
                  wordsPerRow >= width, wordsPerRow <= ExpressGraphicsFrameBuffer.width + 4,
                  words[5].value == 0, words[6].value == 0,
                  (context.keptStateWords[0x0a7]?.first ?? 0) == 0 else { return .rejected }
            pixelDMAWrite = PixelDMAWrite(x: words[0].integer, y: words[1].integer,
                                         width: width, height: height, wordsPerRow: wordsPerRow)
        case 0x1e5:
            setWindow(words: words.map { $0.value })
        case 0x03b:
            (context.viewportLeft, context.viewportRight) = (words[1].number, words[2].number)
            (context.viewportBottom, context.viewportTop) = (words[3].number, words[4].number)
        case 0x03c:
            (context.scissorLeft, context.scissorBottom) = (words[0].integer, words[1].integer)
            (context.scissorRight, context.scissorTop) = (words[2].integer, words[3].integer)
        case 0x004:
            context.visualType = words[0].value
        case 0x005:
            context.colorPlaneWriteMasksBySwapState = [words[0].value & 0x00ff_ffff, words[0].value & 0x00ff_ffff]
        case 0x10b:
            context.colorPlaneWriteMasksBySwapState = [words[0].value & 0x00ff_ffff, words[1].value & 0x00ff_ffff]
        case 0x1e7:
            context.swapState = Int(words[0].value & 1)
        case 0x003:
            context.auxiliaryPlaneWriteMask = words[0].value & 0xf
        case 0x01a:
            context.logicOperation = words[0].value & 0xf
        case 0x013:
            context.shadesSmoothly = words[0].value & 1 != 0
        case 0x01e:
            context.polygonStippleEnabled = false
        case 0x01f:
            context.polygonStippleEnabled = words[0].value & 1 != 0
            context.polygonStippleRows = words.dropFirst().map { $0.value }
        case 0x01b: context.cullsFrontFaces = words[0].value & 1 != 0
        case 0x01c: context.cullsBackFaces = words[0].value & 1 != 0
        case 0x108: context.frontFacesAreCounterClockwise = words[0].value & 1 != 0
        case 0x0e2: context.polygonMode = words[0].value
        case 0x09e:
            clearWindow(red: context.red, green: context.green, blue: context.blue, index: context.colorIndex,
                        frameBuffer: &frameBuffer)
        case 0x104, 0x0a0:
            // Clear colour as three components, or one colour index; the
            // depth part of the longer form has nothing to clear here.
            if fifoWordIndex == 0x68a0 {
                let packed = words[0].value
                func byte(_ shift: UInt32) -> Float { Float((packed >> shift) & 0xff) / 255 }
                if words[2].value & 0x00ff_ffff != 0 {
                    clearWindow(red: byte(0), green: byte(8), blue: byte(16), index: 0, frameBuffer: &frameBuffer)
                }
            } else if fifoWordIndex & ~Self.entryMask != 0 {
                clearWindow(red: 0, green: 0, blue: 0, index: words[0].number, frameBuffer: &frameBuffer)
            } else {
                clearWindow(red: words[0].number, green: words[1].number, blue: words[2].number, index: 0,
                            frameBuffer: &frameBuffer)
            }
        case 0x044, 0x1a4:
            // A polygon starts; its vertex routine follows.
            context.assembledVertices.removeAll(keepingCapacity: true)
        case 0x041, 0x042, 0x168, 0x057, 0x0f1, 0x04a, 0x0f4, 0x051, 0x0fc, 0x0fd:
            break // The vertex routine that follows closes the primitive.
        case 0x05a:
            closeLineLoop(frameBuffer: &frameBuffer)
        case 0x04b:
            // Exchange the two vertices a triangle mesh keeps.
            let count = context.assembledVertices.count
            if count >= 2 {
                context.assembledVertices.swapAt(count - 1, count - 2)
                context.stripVertexCount ^= 1
            }
        case 0x05b:
            context.penPosition = nil
        case 0x052, 0x053:
            drawScreenBox(words: words, isFilled: entry == 0x053, frameBuffer: &frameBuffer)
        case 0x0d0:
            context.characterPosition = (words[0].integer - context.windowOriginX, words[1].integer - context.windowOriginY)
        case 0x068:
            // Screen position of the next character, then a status word.
            let position = context.characterPosition
            return .completed(sharedMemoryWords: [
                (mailbox, UInt32(truncatingIfNeeded: context.windowOriginX + (position?.x ?? 0))),
                (mailbox + 1, UInt32(truncatingIfNeeded: context.windowOriginY + (position?.y ?? 0))),
                (mailbox + 2, position == nil ? 0x8000_0000 : 1)], raisesFinishFlagThree: false)
        case 0x0cd:
            return .completed(sharedMemoryWords: [(mailbox, UInt32(truncatingIfNeeded: context.windowOriginX)),
                                                  (mailbox + 1, UInt32(truncatingIfNeeded: context.windowOriginY))],
                              raisesFinishFlagThree: false)
        case 0x0cf:
            // The current colour as the raster engine's fixed-point values.
            let values: [UInt32] = context.isColorIndexVisual
                ? [UInt32(max(0, context.colorIndex.rounded())) << 11, 0, 0]
                : [context.red, context.green, context.blue].map { Self.eightBitComponent($0) << 11 }
            return .completed(sharedMemoryWords: values.enumerated().map { (mailbox + $0.offset, $0.element) },
                              raisesFinishFlagThree: false)
        case 0x0a3:
            // Everything before this command has been drawn.
            return .completed(sharedMemoryWords: [], raisesFinishFlagThree: true)
        case 0x0ad:
            // Pixels to the mailbox. The program sends no 0x0a3 after it: it
            // polls finish flag 3 at once (IRIX 5.3 interp, the pixel under
            // the pointer), so the flag is raised here.
            guard let readWords = readPixelRectangle(words: words, frameBuffer: frameBuffer) else { return .rejected }
            return .completed(sharedMemoryWords: readWords.enumerated().map { (mailbox + $0.offset, $0.element) },
                              raisesFinishFlagThree: true)
        default:
            context.keptStateWords[entry] = words.map { $0.value }
        }
        return .accepted
    }

    /// Origin x; origin y from the bottom, width, height, clipping ID,
    /// obscured flag, piece count, then up to four visible rectangles as
    /// (right << 11 | left) and (top << 10 | bottom), both ends inclusive.
    private mutating func setWindow(words: [UInt32]) {
        context.windowOriginX = Int(Int32(bitPattern: words[0]))
        context.windowOriginY = Int(Int32(bitPattern: words[1]))
        context.windowWidth = Int(Int32(bitPattern: words[2]))
        context.windowHeight = Int(Int32(bitPattern: words[3]))
        context.windowClippingIdentifier = words[4]
        context.windowIsObscured = words[5] & 1 != 0
        context.visiblePieceCount = Int(words[6])
        // With no piece list and the window obscured the first pair bounds it.
        let listedPieceCount = words[6] == 0 && context.windowIsObscured ? 1 : min(Int(words[6]), 4)
        context.visiblePieces = (0..<listedPieceCount).map { piece in
            let horizontal = words[7 + 2 * piece], vertical = words[8 + 2 * piece]
            return (Int(horizontal & 0x7ff), Int(vertical & 0x3ff),
                    Int((horizontal >> 11) & 0x7ff) + 1, Int((vertical >> 10) & 0x3ff) + 1)
        }
    }

    // MARK: Visibility

    /// Too many visible pieces for a list: the clipping-ID planes the X
    /// server paints say which pixels belong to the window.
    private var usesClippingIdentifierTest: Bool {
        context.visiblePieceCount > 4 || (context.visiblePieceCount == 0 && context.windowIsObscured)
    }

    /// Window, scissor and screen; right and top exclusive.
    private var drawableBox: (left: Int, bottom: Int, right: Int, top: Int) {
        var left = context.windowOriginX, bottom = context.windowOriginY
        var right = left + context.windowWidth, top = bottom + context.windowHeight
        let scissorIsOff = context.scissorLeft == 0 && context.scissorBottom == 0
            && context.scissorRight >= 0x7ff && context.scissorTop >= 0x7ff
        if !scissorIsOff {
            left = max(left, context.windowOriginX + context.scissorLeft)
            bottom = max(bottom, context.windowOriginY + context.scissorBottom)
            right = min(right, context.windowOriginX + context.scissorRight + 1)
            top = min(top, context.windowOriginY + context.scissorTop + 1)
        }
        if context.visiblePieceCount == 0, context.windowIsObscured, let bound = context.visiblePieces.first {
            left = max(left, bound.left); bottom = max(bottom, bound.bottom)
            right = min(right, bound.right); top = min(top, bound.top)
        }
        return (max(left, 0), max(bottom, 0), min(right, ExpressGraphicsFrameBuffer.width),
                min(top, ExpressGraphicsFrameBuffer.height))
    }

    /// A pixel inside the drawable box is visible where it lies in an odd
    /// number of listed pieces (a window box and a hole in it count as two).
    private func isVisibleInsideDrawableBox(x: Int, y: Int, frameBuffer: ExpressGraphicsFrameBuffer) -> Bool {
        if usesClippingIdentifierTest {
            return frameBuffer.clippingIdentifier(x: x, bottomUpY: y) == context.windowClippingIdentifier & 0xf
        }
        guard context.visiblePieceCount > 0 else { return true }
        var containingPieceCount = 0
        for piece in context.visiblePieces where x >= piece.left && x < piece.right && y >= piece.bottom && y < piece.top {
            containingPieceCount += 1
        }
        return containingPieceCount % 2 == 1
    }

    private var hasSimpleVisibility: Bool { !usesClippingIdentifierTest && context.visiblePieceCount == 0 }

    // MARK: Pixel values

    /// A colour component as the board quantises it: 256 steps, 255 at the top.
    static func eightBitComponent(_ value: Float) -> UInt32 {
        UInt32(min(255, max(0, (value * 256).rounded(.down))))
    }

    /// The frame buffer word for a colour (or a colour index, carried in
    /// red) in the planes of the current visual, and the bits to store.
    func planeWrite(red: Float, green: Float, blue: Float) -> (source: UInt32, writeMask: UInt32) {
        let colorMask = context.colorPlaneWriteMasksBySwapState[context.swapState]
        let index = UInt32(max(0, red.rounded()))
        let red8 = Self.eightBitComponent(red), green8 = Self.eightBitComponent(green), blue8 = Self.eightBitComponent(blue)
        switch context.visualType {
        case 8:
            return ((index & 0xf) << 24, context.auxiliaryPlaneWriteMask << 24)
        case 11:
            let planes = context.auxiliaryPlaneWriteMask & 0xc != 0 ? (index << 2) & 0xc : index & 3
            return (planes << 24, context.auxiliaryPlaneWriteMask << 24)
        case 9:
            return ((index & 0xff) * 0x0101, colorMask)
        case 10:
            return ((index & 0xfff) * 0x1001, colorMask)
        case 0:
            // Red bit 3, green bits 2...1, blue bit 0, in both four-bit buffers.
            let pixel = (red8 >> 7) << 3 | (green8 >> 6) << 1 | blue8 >> 7
            return (pixel * 0x11, colorMask)
        case 1:
            // Red bits 7...5, blue 4...3, green 2...0, in both eight-bit buffers.
            let pixel = (red8 >> 5) << 5 | (blue8 >> 6) << 3 | green8 >> 5
            return (pixel * 0x0101, colorMask)
        case 2:
            // Four bits each, red lowest, in both twelve-bit buffers.
            let pixel = red8 >> 4 | (green8 >> 4) << 4 | (blue8 >> 4) << 8
            return (pixel * 0x1001, colorMask)
        default:
            return (red8 | green8 << 8 | blue8 << 16, colorMask)
        }
    }

    /// What a pixel read returns for a frame buffer word in the current
    /// visual (iris-gr2 hq2.rs ReadDecode): a colour as alpha 0xff, blue,
    /// green and red bytes, narrower components widened; a colour index as
    /// it is. Visuals with two buffers read the one 0x10a names, the front
    /// one without it. Widening three, two and one bit components by
    /// repetition and the overlay and popup values are model choices.
    private func readPixelValue(ofFrameBufferWord word: UInt32) -> UInt32 {
        let buffer = (UInt32(context.swapState) ^ (context.keptStateWords[0x10a]?.last ?? 0)) & 1
        func color(_ red: UInt32, _ green: UInt32, _ blue: UInt32) -> UInt32 { 0xff00_0000 | red | green << 8 | blue << 16 }
        switch context.visualType {
        case 8:
            return (word >> 24) & 0xf
        case 11:
            let planes = (word >> 24) & 0xf
            return context.auxiliaryPlaneWriteMask & 0xc != 0 ? planes >> 2 : planes & 3
        case 9:
            return (word >> (8 * buffer)) & 0xff
        case 10:
            return (word >> (12 * buffer)) & 0xfff
        case 0:
            let pixel = (word >> (4 * buffer)) & 0xf
            return color((pixel >> 3) * 0xff, ((pixel >> 1) & 3) * 0x55, (pixel & 1) * 0xff)
        case 1:
            let pixel = (word >> (8 * buffer)) & 0xff
            let red = pixel >> 5, blue = (pixel >> 3) & 3, green = pixel & 7
            return color(red << 5 | red << 2 | red >> 1, green << 5 | green << 2 | green >> 1, blue * 0x55)
        case 2:
            let pixel = (word >> (12 * buffer)) & 0xfff
            return color((pixel & 0xf) * 0x11, ((pixel >> 4) & 0xf) * 0x11, (pixel >> 8) * 0x11)
        default:
            return 0xff00_0000 | word & 0x00ff_ffff
        }
    }

    /// Command 0x0ad (HQ2.h READ_RECT): left x; bottom y, width, height,
    /// words a row, 0, 0, window relative. The words go to the mailbox,
    /// bottom row first. 0x0a7 says how many pixels share a word: 0 one,
    /// 1 two, 2 four, the first in the most significant bits. IRIS GL names
    /// one word a row whatever the width, so a row takes the words its
    /// pixels need when that is more. The read is not clipped to the window
    /// (interp and cedit take colours from other windows); a pixel off the
    /// screen reads zero. Rows the shared memory has no room for are left
    /// out. nil for an unknown packing.
    private func readPixelRectangle(words: [ReceivedWord], frameBuffer: ExpressGraphicsFrameBuffer) -> [UInt32]? {
        let packing = context.keptStateWords[0x0a7]?.first ?? 0
        guard packing <= 2 else { return nil }
        let pixelsPerWord = 1 << Int(packing), bitsPerPixel = UInt32(32) >> packing
        let width = min(max(words[2].integer, 0), ExpressGraphicsFrameBuffer.width)
        let namedWordsPerRow = packing == 0 ? 0 : min(max(words[4].integer, 0), ExpressGraphicsFrameBuffer.width)
        let wordsPerRow = max(namedWordsPerRow, (width + pixelsPerWord - 1) / pixelsPerWord)
        guard wordsPerRow > 0 else { return [] }
        let mailboxRoom = Int(ExpressGraphics.sharedMemorySize) / 4 - Self.readbackMailboxSharedMemoryWord
        let rowCount = min(max(words[3].integer, 0), mailboxRoom / wordsPerRow)
        var readWords = [UInt32](repeating: 0, count: rowCount * wordsPerRow)
        for row in 0..<rowCount {
            let y = context.windowOriginY + words[1].integer + row
            guard y >= 0, y < ExpressGraphicsFrameBuffer.height else { continue }
            for column in 0..<width {
                let x = context.windowOriginX + words[0].integer + column
                guard x >= 0, x < ExpressGraphicsFrameBuffer.width else { continue }
                let value = readPixelValue(ofFrameBufferWord: frameBuffer.pixelWord(x: x, y: y))
                let keptBits = bitsPerPixel == 32 ? value : value & (1 << bitsPerPixel - 1)
                readWords[row * wordsPerRow + column / pixelsPerWord]
                    |= keptBits << (32 - bitsPerPixel * UInt32(column % pixelsPerWord + 1))
            }
        }
        return readWords
    }

    // MARK: Recording for the Metal renderer

    /// Empty when every pixel of the drawable box is visible; else 1 and a
    /// clipping ID, or 2, a count and that many boxes.
    private var visibilityWords: [UInt32] {
        if usesClippingIdentifierTest { return [1, context.windowClippingIdentifier & 0xf] }
        guard context.visiblePieceCount > 0 else { return [] }
        return [2, UInt32(context.visiblePieces.count)] + context.visiblePieces.flatMap {
            [UInt32($0.left), UInt32($0.bottom), UInt32($0.right), UInt32($0.top)]
        }
    }

    private static func word(_ value: Int) -> UInt32 { UInt32(truncatingIfNeeded: value) }

    /// Bounds in screen pixels, right and top exclusive.
    private func record(_ kind: ExpressGraphicsMetalRenderer.Kind, left: Int, bottom: Int, right: Int, top: Int,
                        red: Float, green: Float, blue: Float, stippled: Bool = false, data: [UInt32] = [],
                        parameters: [UInt32] = [], renderer: ExpressGraphicsMetalRenderer) {
        let box = drawableBox, write = planeWrite(red: red, green: green, blue: blue)
        let stipple = stippled && context.polygonStippleEnabled
            ? [Self.word(context.windowOriginX), Self.word(context.windowOriginY)] + context.polygonStippleRows : []
        renderer.draw(kind, left: max(left, box.left), bottom: max(bottom, box.bottom), right: min(right, box.right),
                      top: min(top, box.top), source: write.source, writeMask: write.writeMask,
                      rasterOperation: context.logicOperation, clip: visibilityWords, stipple: stipple, data: data,
                      parameters: parameters)
    }

    /// The pixels a polygon can cover, for its record's bounds.
    private static func bounds(_ vertices: [WindowVertex]) -> (left: Int, bottom: Int, right: Int, top: Int) {
        let x = vertices.map { $0.x }, y = vertices.map { $0.y }
        return (Int(x.min()!.rounded(.down)), Int(y.min()!.rounded(.down)), Int(x.max()!.rounded(.up)), Int(y.max()!.rounded(.up)))
    }

    /// Both end points are drawn. One colour, or the vertices' own.
    private func recordLine(_ start: WindowVertex, _ end: WindowVertex, color: (Float, Float, Float)?,
                            renderer: ExpressGraphicsMetalRenderer) {
        let startX = Int(start.x.rounded(.down)), startY = Int(start.y.rounded(.down))
        let endX = Int(end.x.rounded(.down)), endY = Int(end.y.rounded(.down))
        let constant = color ?? (end.red, end.green, end.blue)
        let colors = color != nil ? [] : [start.red, start.green, start.blue, end.red, end.green, end.blue].map { $0.bitPattern }
        record(.line, left: min(startX, endX), bottom: min(startY, endY), right: max(startX, endX) + 1, top: max(startY, endY) + 1,
               red: constant.0, green: constant.1, blue: constant.2, data: colors,
               parameters: [Self.word(startX), Self.word(startY), Self.word(endX), Self.word(endY), color == nil ? 1 : 0,
                            context.visualType, context.auxiliaryPlaneWriteMask], renderer: renderer)
    }

    private func drawRun(y: Int, fromX: Int, toX: Int, red: Float, green: Float, blue: Float,
                         stippled: Bool = false, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let box = drawableBox
        guard y >= box.bottom, y < box.top else { return }
        let firstX = max(fromX, box.left), endX = min(toX, box.right)
        guard firstX < endX else { return }
        let write = planeWrite(red: red, green: green, blue: blue)
        if let renderer = frameBuffer.renderer {
            if endX == firstX + 1 {
                renderer.drawPixel(x: firstX, y: y, source: write.source, writeMask: write.writeMask,
                                   rasterOperation: context.logicOperation, clip: visibilityWords)
            } else {
                record(.box, left: firstX, bottom: y, right: endX, top: y + 1, red: red, green: green, blue: blue,
                       stippled: stippled, renderer: renderer)
            }
            return
        }
        for x in firstX..<endX where hasSimpleVisibility || isVisibleInsideDrawableBox(x: x, y: y, frameBuffer: frameBuffer) {
            if stippled && !polygonStippleAllows(x: x, y: y) { continue }
            frameBuffer.combinePixel(x: x, bottomUpY: y, source: write.source, writeMask: write.writeMask,
                                     rasterOperation: context.logicOperation)
        }
    }

    /// HQ2.h: row zero is the bottom window row; the MSB is its leftmost pixel.
    private func polygonStippleAllows(x: Int, y: Int) -> Bool {
        guard context.polygonStippleEnabled else { return true }
        let row = (y - context.windowOriginY) & 31
        let column = (x - context.windowOriginX) & 31
        return context.polygonStippleRows[row] & (0x8000_0000 >> UInt32(column)) != 0
    }

    private func drawPixel(x: Int, y: Int, red: Float, green: Float, blue: Float,
                           frameBuffer: inout ExpressGraphicsFrameBuffer) {
        drawRun(y: y, fromX: x, toX: x + 1, red: red, green: green, blue: blue, frameBuffer: &frameBuffer)
    }

    private mutating func clearWindow(red: Float, green: Float, blue: Float, index: Float,
                                      frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let box = drawableBox
        guard box.left < box.right, box.bottom < box.top else { return }
        let carriedRed = context.isColorIndexVisual ? index : red
        if let renderer = frameBuffer.renderer {
            record(.box, left: box.left, bottom: box.bottom, right: box.right, top: box.top, red: carriedRed,
                   green: green, blue: blue, renderer: renderer)
            frameBuffer.noteChange()
            drawnPrimitiveCount += 1
            return
        }
        for y in box.bottom..<box.top {
            drawRun(y: y, fromX: box.left, toX: box.right, red: carriedRed, green: green, blue: blue, frameBuffer: &frameBuffer)
        }
        frameBuffer.noteChange()
        drawnPrimitiveCount += 1
    }

    // MARK: Transformation and clipping

    private mutating func transform(_ x: Float, _ y: Float, _ z: Float, _ w: Float) -> ClipVertex {
        if !context.combinedMatrixIsCurrent {
            // Object to clip coordinates: model-view first, then projection.
            let modelView = context.modelViewMatrix, projection = context.projectionMatrix
            var combined = [Float](repeating: 0, count: 16)
            for row in 0..<4 {
                for column in 0..<4 {
                    var sum: Float = 0
                    for k in 0..<4 { sum += modelView[row * 4 + k] * projection[k * 4 + column] }
                    combined[row * 4 + column] = sum
                }
            }
            context.combinedMatrix = combined
            context.combinedMatrixIsCurrent = true
        }
        let m = context.combinedMatrix
        func component(_ column: Int) -> Float { x * m[column] + y * m[4 + column] + z * m[8 + column] + w * m[12 + column] }
        let color = litColor()
        return ClipVertex(x: component(0), y: component(1), z: component(2), w: component(3),
                          red: color.x, green: color.y, blue: color.z)
    }

    /// Front-material, directional lighting; local, spot and two-sided paths are not yet modelled.
    private func litColor() -> SIMD3<Float> {
        let enabled = (context.keptStateWords[0x0db] ?? context.keptStateWords[0x10e])?.last ?? 0
        guard enabled != 0, !context.irisColorOverridesLighting, !context.isColorIndexVisual else {
            return SIMD3(context.isColorIndexVisual ? context.colorIndex : context.red, context.green, context.blue)
        }
        func vector(_ token: UInt32, _ fallback: Float = 0) -> SIMD3<Float> {
            guard let words = context.keptStateWords[token], words.count >= 3 else {
                return SIMD3(repeating: fallback)
            }
            return SIMD3(Float(bitPattern: words[0]), Float(bitPattern: words[1]), Float(bitPattern: words[2]))
        }
        func dot(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float { a.x * b.x + a.y * b.y + a.z * b.z }
        func unit(_ a: SIMD3<Float>) -> SIMD3<Float> {
            let length = dot(a, a).squareRoot()
            return length > 0 ? a / length : SIMD3(repeating: 0)
        }
        let n = context.normal
        let matrix = context.keptStateWords[0x039]?.map { Float(bitPattern: $0) } ?? [1, 0, 0, 0, 1, 0, 0, 0, 1]
        var normal = SIMD3(n.x * matrix[0] + n.y * matrix[3] + n.z * matrix[6],
                           n.x * matrix[1] + n.y * matrix[4] + n.z * matrix[7],
                           n.x * matrix[2] + n.y * matrix[5] + n.z * matrix[8])
        if (context.keptStateWords[0x082]?.first ?? 0) != 0 { normal = unit(normal) }
        let ambient = vector(0x078, 0.2), diffuse = vector(0x07a, 0.8), specular = vector(0x07c)
        var color = vector(0x076) + ambient * vector(0x075)
        var slot = Int(context.lightParameters[4] ?? -1)
        let count = min(8, max(0, Int(context.lightParameters[10] ?? 0)))
        for _ in 0..<count {
            guard (0..<8).contains(slot) else { break }
            let light = context.lights[slot]
            let direction = unit(SIMD3(light.position.x, light.position.y, light.position.z))
            let lambert = max(0, dot(normal, direction))
            color += diffuse * light.diffuse * lambert
            if lambert > 0, context.specularTable.count == 128 {
                let cosine = max(0, dot(normal, unit(direction + SIMD3<Float>(0, 0, 1))))
                let tablePosition = (cosine - (context.lightParameters[3] ?? 0)) * (context.lightParameters[2] ?? 1)
                let index = min(127, max(0, Int(tablePosition)))
                color += specular * light.specular * context.specularTable[index]
            }
            slot = light.next
        }
        return SIMD3(min(1, max(0, color.x)), min(1, max(0, color.y)), min(1, max(0, color.z)))
    }

    static func isInsideViewVolume(_ vertex: ClipVertex) -> Bool {
        vertex.w > 0 && abs(vertex.x) <= vertex.w && abs(vertex.y) <= vertex.w && abs(vertex.z) <= vertex.w
    }

    /// Screen position in pixels, y up, snapped to sixteenths of a pixel.
    private func windowVertex(of vertex: ClipVertex) -> WindowVertex? {
        guard vertex.w > 0 else { return nil }
        let normalizedX = vertex.x / vertex.w, normalizedY = vertex.y / vertex.w
        func snapped(_ value: Float) -> Float { (value * 16).rounded() / 16 }
        let x = Float(context.windowOriginX) + context.viewportLeft
            + (normalizedX + 1) * 0.5 * (context.viewportRight - context.viewportLeft + 1)
        let y = Float(context.windowOriginY) + context.viewportBottom
            + (normalizedY + 1) * 0.5 * (context.viewportTop - context.viewportBottom + 1)
        return WindowVertex(x: snapped(x), y: snapped(y), red: vertex.red, green: vertex.green, blue: vertex.blue)
    }

    /// Signed distances to the six faces of the view volume; inside is >= 0.
    private static func boundaryDistance(_ vertex: ClipVertex, plane: Int) -> Float {
        switch plane {
        case 0: return vertex.w + vertex.x
        case 1: return vertex.w - vertex.x
        case 2: return vertex.w + vertex.y
        case 3: return vertex.w - vertex.y
        case 4: return vertex.w + vertex.z
        default: return vertex.w - vertex.z
        }
    }

    private static func interpolated(_ a: ClipVertex, _ b: ClipVertex, _ t: Float) -> ClipVertex {
        func mix(_ p: Float, _ q: Float) -> Float { p + (q - p) * t }
        return ClipVertex(x: mix(a.x, b.x), y: mix(a.y, b.y), z: mix(a.z, b.z), w: mix(a.w, b.w),
                          red: mix(a.red, b.red), green: mix(a.green, b.green), blue: mix(a.blue, b.blue))
    }

    private static func clippedPolygon(_ polygon: [ClipVertex]) -> [ClipVertex] {
        var vertices = polygon
        for plane in 0..<6 where vertices.count >= 3 {
            var kept = [ClipVertex]()
            for index in vertices.indices {
                let current = vertices[index], next = vertices[(index + 1) % vertices.count]
                let currentDistance = boundaryDistance(current, plane: plane), nextDistance = boundaryDistance(next, plane: plane)
                if currentDistance >= 0 { kept.append(current) }
                if (currentDistance >= 0) != (nextDistance >= 0) {
                    kept.append(interpolated(current, next, currentDistance / (currentDistance - nextDistance)))
                }
            }
            vertices = kept
        }
        return vertices.count >= 3 ? vertices : []
    }

    private static func clippedLine(_ from: ClipVertex, _ to: ClipVertex) -> (ClipVertex, ClipVertex)? {
        var start: Float = 0, end: Float = 1
        for plane in 0..<6 {
            let fromDistance = boundaryDistance(from, plane: plane), toDistance = boundaryDistance(to, plane: plane)
            if fromDistance < 0 && toDistance < 0 { return nil }
            if fromDistance < 0 { start = max(start, fromDistance / (fromDistance - toDistance)) }
            if toDistance < 0 { end = min(end, fromDistance / (fromDistance - toDistance)) }
        }
        guard start <= end else { return nil }
        return (interpolated(from, to, start), interpolated(from, to, end))
    }

    // MARK: Primitive assembly

    private mutating func receiveVertex(_ vertex: ClipVertex, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        switch context.vertexRoutine {
        case 0x065:
            break // Outside a primitive.
        case 0x123:
            drawPoint(vertex, frameBuffer: &frameBuffer)
        case 0x0eb:
            context.assembledVertices.append(vertex)
            if context.assembledVertices.count == 2 {
                drawLine(from: context.assembledVertices[0], to: vertex, frameBuffer: &frameBuffer)
                context.assembledVertices.removeAll(keepingCapacity: true)
            }
        case 0x056, 0x059:
            // Keep the first vertex for closing a loop, and the last one.
            if let last = context.assembledVertices.last { drawLine(from: last, to: vertex, frameBuffer: &frameBuffer) }
            if context.assembledVertices.count == 2 { context.assembledVertices.removeLast() }
            context.assembledVertices.append(vertex)
        case 0x0f2:
            context.assembledVertices.append(vertex)
            if context.assembledVertices.count == 3 {
                drawPolygon(context.assembledVertices, frameBuffer: &frameBuffer)
                context.assembledVertices.removeAll(keepingCapacity: true)
            }
        case 0x047:
            // Triangle strip: every other triangle is wound the other way.
            context.assembledVertices.append(vertex)
            if context.assembledVertices.count == 3 {
                let triangle = context.assembledVertices
                drawPolygon(context.stripVertexCount % 2 == 0 ? triangle : [triangle[1], triangle[0], triangle[2]],
                            frameBuffer: &frameBuffer)
                context.assembledVertices.removeFirst()
                context.stripVertexCount += 1
            }
        case 0x0ed:
            context.assembledVertices.append(vertex)
            if context.assembledVertices.count == 3 {
                drawPolygon(context.assembledVertices, frameBuffer: &frameBuffer)
                context.assembledVertices.remove(at: 1)
            }
        case 0x0f5:
            context.assembledVertices.append(vertex)
            if context.assembledVertices.count == 4 {
                drawPolygon(context.assembledVertices, frameBuffer: &frameBuffer)
                context.assembledVertices.removeAll(keepingCapacity: true)
            }
        case 0x04d:
            context.assembledVertices.append(vertex)
            if context.assembledVertices.count == 4 {
                let strip = context.assembledVertices
                drawPolygon([strip[0], strip[1], strip[3], strip[2]], frameBuffer: &frameBuffer)
                context.assembledVertices.removeFirst(2)
            }
        case 0x0f8, 0x1ae:
            if context.assembledVertices.count < 256 { context.assembledVertices.append(vertex) }
        default:
            break
        }
    }

    private mutating func finishAssembledPrimitive(frameBuffer: inout ExpressGraphicsFrameBuffer) {
        if context.vertexRoutine == 0x0f8 || context.vertexRoutine == 0x1ae, context.assembledVertices.count >= 3 {
            drawPolygon(context.assembledVertices, frameBuffer: &frameBuffer)
        }
    }

    private mutating func closeLineLoop(frameBuffer: inout ExpressGraphicsFrameBuffer) {
        guard context.vertexRoutine == 0x059, context.assembledVertices.count == 2 else { return }
        drawLine(from: context.assembledVertices[1], to: context.assembledVertices[0], frameBuffer: &frameBuffer)
    }

    // MARK: Drawing

    private mutating func drawPoint(_ vertex: ClipVertex, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        guard Self.isInsideViewVolume(vertex), let point = windowVertex(of: vertex) else { return }
        drawPixel(x: Int(point.x.rounded(.down)), y: Int(point.y.rounded(.down)), red: point.red, green: point.green,
                  blue: point.blue, frameBuffer: &frameBuffer)
        frameBuffer.noteChange()
        drawnPrimitiveCount += 1
    }

    /// One pixel wide; both end points are drawn. Colours run along the line
    /// when shading is smooth, else the line takes its end point's colour.
    private mutating func drawLine(from: ClipVertex, to: ClipVertex, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        guard let (clippedFrom, clippedTo) = Self.clippedLine(from, to),
              let start = windowVertex(of: clippedFrom), let end = windowVertex(of: clippedTo) else { return }
        let startX = Int(start.x.rounded(.down)), startY = Int(start.y.rounded(.down))
        let endX = Int(end.x.rounded(.down)), endY = Int(end.y.rounded(.down))
        let stepCount = max(abs(endX - startX), abs(endY - startY))
        guard stepCount <= 4 * ExpressGraphicsFrameBuffer.width else { return }
        if let renderer = frameBuffer.renderer {
            recordLine(start, end, color: context.shadesSmoothly ? nil : (to.red, to.green, to.blue), renderer: renderer)
            frameBuffer.noteChange()
            drawnPrimitiveCount += 1
            return
        }
        for step in 0...stepCount {
            let t = stepCount == 0 ? 0 : Float(step) / Float(stepCount)
            let x = startX + Int((Float(endX - startX) * t).rounded()), y = startY + Int((Float(endY - startY) * t).rounded())
            drawPixel(x: x, y: y, red: context.shadesSmoothly ? start.red + (end.red - start.red) * t : to.red,
                      green: context.shadesSmoothly ? start.green + (end.green - start.green) * t : to.green,
                      blue: context.shadesSmoothly ? start.blue + (end.blue - start.blue) * t : to.blue,
                      frameBuffer: &frameBuffer)
        }
        frameBuffer.noteChange()
        drawnPrimitiveCount += 1
    }

    /// A convex polygon. A pixel is filled when its centre lies inside;
    /// spans take their left end and leave their right end.
    private mutating func drawPolygon(_ polygon: [ClipVertex], frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let clipped = polygon.allSatisfy(Self.isInsideViewVolume) ? polygon : Self.clippedPolygon(polygon)
        var vertices = [WindowVertex]()
        for vertex in clipped {
            guard let windowVertex = windowVertex(of: vertex) else { return }
            vertices.append(windowVertex)
        }
        guard vertices.count >= 3 else { return }
        var doubledArea: Float = 0
        for index in vertices.indices {
            let current = vertices[index], next = vertices[(index + 1) % vertices.count]
            doubledArea += current.x * next.y - next.x * current.y
        }
        let isFrontFace = (doubledArea > 0) == context.frontFacesAreCounterClockwise
        if doubledArea == 0 || (isFrontFace ? context.cullsFrontFaces : context.cullsBackFaces) { return }
        drawnPrimitiveCount += 1
        defer { frameBuffer.noteChange() }
        switch context.polygonMode {
        case 2:
            for vertex in vertices {
                drawPixel(x: Int(vertex.x.rounded(.down)), y: Int(vertex.y.rounded(.down)), red: vertex.red,
                          green: vertex.green, blue: vertex.blue, frameBuffer: &frameBuffer)
            }
            return
        case 3:
            for index in vertices.indices {
                outlineEdge(vertices[index], vertices[(index + 1) % vertices.count], frameBuffer: &frameBuffer)
            }
            return
        default:
            break
        }
        if !context.shadesSmoothly {
            let color = polygon[polygon.count - 1]
            fillFlat(vertices, red: color.red, green: color.green, blue: color.blue, frameBuffer: &frameBuffer)
            return
        }
        let last = vertices[vertices.count - 1]
        let hasOneColor = vertices.allSatisfy { $0.red == last.red && $0.green == last.green && $0.blue == last.blue }
        if hasOneColor {
            fillFlat(vertices, red: last.red, green: last.green, blue: last.blue, frameBuffer: &frameBuffer)
        } else {
            // Colours run linearly over each triangle of a fan.
            for index in 1..<(vertices.count - 1) {
                fillShaded([vertices[0], vertices[index], vertices[index + 1]], frameBuffer: &frameBuffer)
            }
        }
    }

    private func outlineEdge(_ start: WindowVertex, _ end: WindowVertex, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let startX = Int(start.x.rounded(.down)), startY = Int(start.y.rounded(.down))
        let endX = Int(end.x.rounded(.down)), endY = Int(end.y.rounded(.down))
        let stepCount = max(abs(endX - startX), abs(endY - startY))
        guard stepCount <= 4 * ExpressGraphicsFrameBuffer.width else { return }
        if let renderer = frameBuffer.renderer {
            recordLine(start, end, color: (end.red, end.green, end.blue), renderer: renderer)
            return
        }
        for step in 0...stepCount {
            let t = stepCount == 0 ? 0 : Float(step) / Float(stepCount)
            drawPixel(x: startX + Int((Float(endX - startX) * t).rounded()), y: startY + Int((Float(endY - startY) * t).rounded()),
                      red: end.red, green: end.green, blue: end.blue, frameBuffer: &frameBuffer)
        }
    }

    /// The rows whose pixel centres a polygon covers, clipped to the screen.
    private static func coveredRows(_ vertices: [WindowVertex]) -> ClosedRange<Int>? {
        let lowest = vertices.map { $0.y }.min()!, highest = vertices.map { $0.y }.max()!
        let firstRow = max(Int((lowest - 0.5).rounded(.up)), 0)
        let lastRow = min(Int((highest - 0.5).rounded(.up)) - 1, ExpressGraphicsFrameBuffer.height - 1)
        return firstRow <= lastRow ? firstRow...lastRow : nil
    }

    private func fillFlat(_ vertices: [WindowVertex], red: Float, green: Float, blue: Float,
                          frameBuffer: inout ExpressGraphicsFrameBuffer) {
        if let renderer = frameBuffer.renderer {
            let bounds = Self.bounds(vertices)
            record(.flatPolygon, left: bounds.left, bottom: bounds.bottom, right: bounds.right, top: bounds.top,
                   red: red, green: green, blue: blue, stippled: true,
                   data: vertices.flatMap { [$0.x.bitPattern, $0.y.bitPattern] }, parameters: [UInt32(vertices.count)],
                   renderer: renderer)
            return
        }
        guard let rows = Self.coveredRows(vertices) else { return }
        for row in rows {
            let centerY = Float(row) + 0.5
            var left = Float.infinity, right = -Float.infinity
            for index in vertices.indices {
                let a = vertices[index], b = vertices[(index + 1) % vertices.count]
                guard a.y != b.y, centerY >= min(a.y, b.y), centerY < max(a.y, b.y) else { continue }
                let crossing = a.x + (centerY - a.y) * (b.x - a.x) / (b.y - a.y)
                left = min(left, crossing); right = max(right, crossing)
            }
            guard left < right else { continue }
            drawRun(y: row, fromX: Int((left - 0.5).rounded(.up)), toX: Int((right - 0.5).rounded(.up)),
                    red: red, green: green, blue: blue, stippled: true, frameBuffer: &frameBuffer)
        }
    }

    private func fillShaded(_ triangle: [WindowVertex], frameBuffer: inout ExpressGraphicsFrameBuffer) {
        if let renderer = frameBuffer.renderer {
            let bounds = Self.bounds(triangle)
            record(.shadedTriangle, left: bounds.left, bottom: bounds.bottom, right: bounds.right, top: bounds.top,
                   red: 0, green: 0, blue: 0, stippled: true,
                   data: triangle.flatMap { [$0.x, $0.y, $0.red, $0.green, $0.blue].map { $0.bitPattern } },
                   parameters: [context.visualType, context.auxiliaryPlaneWriteMask], renderer: renderer)
            return
        }
        guard let rows = Self.coveredRows(triangle) else { return }
        let box = drawableBox
        for row in rows where row >= box.bottom && row < box.top {
            let centerY = Float(row) + 0.5
            var crossings = [WindowVertex]()
            for index in 0..<3 {
                let a = triangle[index], b = triangle[(index + 1) % 3]
                guard a.y != b.y, centerY >= min(a.y, b.y), centerY < max(a.y, b.y) else { continue }
                let t = (centerY - a.y) / (b.y - a.y)
                crossings.append(WindowVertex(x: a.x + (b.x - a.x) * t, y: centerY, red: a.red + (b.red - a.red) * t,
                                              green: a.green + (b.green - a.green) * t, blue: a.blue + (b.blue - a.blue) * t))
            }
            guard crossings.count == 2 else { continue }
            let left = crossings[0].x <= crossings[1].x ? crossings[0] : crossings[1]
            let right = crossings[0].x <= crossings[1].x ? crossings[1] : crossings[0]
            guard left.x < right.x else { continue }
            let firstX = max(Int((left.x - 0.5).rounded(.up)), box.left)
            let endX = min(Int((right.x - 0.5).rounded(.up)), box.right)
            guard firstX < endX else { continue }
            for x in firstX..<endX where polygonStippleAllows(x: x, y: row) {
                let t = (Float(x) + 0.5 - left.x) / (right.x - left.x)
                drawPixel(x: x, y: row, red: left.red + (right.red - left.red) * t,
                          green: left.green + (right.green - left.green) * t,
                          blue: left.blue + (right.blue - left.blue) * t, frameBuffer: &frameBuffer)
            }
        }
    }

    /// Two corners; the box between their screen positions, filled or as a
    /// one-pixel outline, in the current colour.
    private mutating func drawScreenBox(words: [ReceivedWord], isFilled: Bool,
                                        frameBuffer: inout ExpressGraphicsFrameBuffer) {
        guard let first = windowVertex(of: transform(words[0].number, words[1].number, 0, 1)),
              let second = windowVertex(of: transform(words[2].number, words[3].number, 0, 1)) else { return }
        let red = first.red, green = first.green, blue = first.blue
        drawnPrimitiveCount += 1
        defer { frameBuffer.noteChange() }
        if isFilled {
            let left = min(first.x, second.x), right = max(first.x, second.x)
            let bottom = min(first.y, second.y), top = max(first.y, second.y)
            let corners = [(left, bottom), (right, bottom), (right, top), (left, top)]
            fillFlat(corners.map { WindowVertex(x: $0.0, y: $0.1, red: red, green: green, blue: blue) },
                     red: red, green: green, blue: blue, frameBuffer: &frameBuffer)
            return
        }
        let left = Int(min(first.x, second.x).rounded(.down)), right = Int(max(first.x, second.x).rounded(.down))
        let bottom = Int(min(first.y, second.y).rounded(.down)), top = Int(max(first.y, second.y).rounded(.down))
        guard right - left <= 4 * ExpressGraphicsFrameBuffer.width, top - bottom <= 4 * ExpressGraphicsFrameBuffer.height else { return }
        drawRun(y: bottom, fromX: left, toX: right + 1, red: red, green: green, blue: blue, frameBuffer: &frameBuffer)
        if top > bottom { drawRun(y: top, fromX: left, toX: right + 1, red: red, green: green, blue: blue, frameBuffer: &frameBuffer) }
        guard top - bottom >= 2 else { return }
        if let renderer = frameBuffer.renderer {
            for x in right > left ? [left, right] : [left] {
                record(.box, left: x, bottom: bottom + 1, right: x + 1, top: top, red: red, green: green, blue: blue,
                       renderer: renderer)
            }
            return
        }
        for y in (bottom + 1)..<top {
            drawPixel(x: left, y: y, red: red, green: green, blue: blue, frameBuffer: &frameBuffer)
            if right > left { drawPixel(x: right, y: y, red: red, green: green, blue: blue, frameBuffer: &frameBuffer) }
        }
    }

    /// Width and height; origin x and y; advance x and y (sixteen bits each);
    /// flags; then the rows from the top one down, most significant bit
    /// leftmost. Two sixteen-bit rows share a word, the low half first, in
    /// the first two forms; bit 0 of the flags clear means the first half is
    /// padding. The third form has one thirty-two bit row a word.
    private mutating func drawCharacter(entry: UInt32, words: [UInt32], frameBuffer: inout ExpressGraphicsFrameBuffer) {
        func highHalf(_ word: UInt32) -> Int { Int(Int16(truncatingIfNeeded: word >> 16)) }
        func lowHalf(_ word: UInt32) -> Int { Int(Int16(truncatingIfNeeded: word)) }
        let width = highHalf(words[0]), height = lowHalf(words[0])
        let position = context.characterPosition
        if let position {
            context.characterPosition = (position.x + highHalf(words[2]), position.y + lowHalf(words[2]))
        }
        guard let position, width > 0, height > 0, width <= 32 else { return }
        var rows = [UInt32]()
        if entry == 0x06d || entry == 0x06e {
            rows = Array(words[4...])
        } else {
            for word in words[4...] { rows.append((word & 0xffff) << 16); rows.append(word & 0xffff_0000) }
            if words[3] & 1 == 0 { rows.removeFirst() }
        }
        let left = context.windowOriginX + position.x - highHalf(words[1])
        let top = context.windowOriginY + position.y - lowHalf(words[1]) + height - 1
        let red = context.isColorIndexVisual ? context.colorIndex : context.red
        if let renderer = frameBuffer.renderer {
            let drawnRows = Array(rows.prefix(height))
            record(.bitmap, left: left, bottom: top + 1 - drawnRows.count, right: left + width, top: top + 1, red: red,
                   green: context.green, blue: context.blue, data: drawnRows,
                   parameters: [Self.word(left), Self.word(top), 1, Self.word(-1)], renderer: renderer)
            frameBuffer.noteChange()
            drawnPrimitiveCount += 1
            return
        }
        for (rowIndex, rowBits) in rows.prefix(height).enumerated() {
            for column in 0..<width where rowBits & (0x8000_0000 >> UInt32(column)) != 0 {
                drawPixel(x: left + column, y: top - rowIndex, red: red, green: context.green, blue: context.blue,
                          frameBuffer: &frameBuffer)
            }
        }
        frameBuffer.noteChange()
        drawnPrimitiveCount += 1
    }
}
