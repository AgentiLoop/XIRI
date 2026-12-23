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
// Modelled: matrices, viewport, scissor, window clip list, user clip planes,
// colour and colour index, lighting, fog and depth cueing (see
// ExpressGraphicsGeometryLighting.swift), blending and dithering
// (ExpressGraphicsFragmentStyle.swift), clear, points, lines with width,
// stipple and smoothing, triangles, quadrilaterals and polygons, polygon
// stipples, screen boxes, character bitmaps, the spans and single pixels of
// textured primitives, and pixel transfers
// (ExpressGraphicsGeometryPixelTransfer.swift).
// GR2 has no texture unit: IRIX's libraries texture on the CPU and send the
// pixels, so texture coordinates (0x032) need no work here. Without the Z
// option the libraries keep a Z-buffer in memory too and send single pixels;
// with it the board tests depth and stencil (ExpressGraphicsDepthPlanes.swift).
// Curves and surfaces: ExpressGraphicsGeometryEvaluators.swift.
// Not modelled: volume and CMYK pixel modes.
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

    struct ReceivedWord: Codable {
        let value: UInt32
        let isInteger: Bool
        var number: Float { isInteger ? Float(Int32(bitPattern: value)) : Float(bitPattern: value) }
        var integer: Int { Int(Int32(bitPattern: value)) }
    }

    // MARK: Rendering context state

    struct ClipVertex: Codable {
        var x: Float, y: Float, z: Float, w: Float
        var color: SIMD4<Float>
        var backColor: SIMD4<Float>
        var eye = SIMD4<Float>(0, 0, 0, 1)
        /// What flat shading takes instead, for a piece of a cut polygon.
        var flatColor: SIMD4<Float>?, flatBackColor: SIMD4<Float>?
    }

    struct WindowVertex {
        var x: Float, y: Float
        var z: Float = 0
        var color: SIMD4<Float>
    }

    struct ScreenPiece: Codable { var left: Int, bottom: Int, right: Int, top: Int }
    struct CharacterRowHeader: Codable { var width: Int, height: Int, originX: Int, originY: Int, wordCount: Int }
    struct CharacterPosition: Codable {
        var x: Int, y: Int
        init(_ x: Int, _ y: Int) { (self.x, self.y) = (x, y) }
    }

    struct RenderingContext: Codable {
        var normal = SIMD3<Float>(0, 0, 1)
        var lights = [Light](repeating: Light(), count: 8)
        var selectedLight = 0
        var lightParameters = [Int: Float]()
        var lightModel = [Int: Float]()
        /// 0 and 1 the front and back specular tables, 2 + n light n's spot.
        var lightingTables = [Int: [Float]]()
        var tableTarget = 0
        var irisColorOverridesLighting = false

        // Window, from the kernel: screen coordinates with y up.
        var windowOriginX = 0, windowOriginY = 0
        var windowWidth = ExpressGraphicsFrameBuffer.width, windowHeight = ExpressGraphicsFrameBuffer.height
        var windowClippingIdentifier: UInt32 = 0
        var windowIsObscured = false
        var visiblePieceCount = 0
        /// Left, bottom, right and top; right and top exclusive.
        var visiblePieces = [ScreenPiece]()

        /// 4 twenty-four bit colour, 2 twelve-bit, 1 eight-bit, 0 four-bit;
        /// 9 and 10 eight- and twelve-bit colour index; 8 and 11 the overlay
        /// and popup planes.
        var visualType: UInt32 = 4
        var colorPlaneWriteMasksBySwapState: [UInt32] = [0x00ff_ffff, 0x00ff_ffff]
        var swapState = 0
        var auxiliaryPlaneWriteMask: UInt32 = 0
        var logicOperation: UInt32 = 3

        var red: Float = 1, green: Float = 1, blue: Float = 1, alpha: Float = 1
        var colorIndex: Float = 0

        /// Row-vector matrices as sent: sixteen words, translation in 12...14.
        var modelViewMatrix = RenderingContext.identityMatrix
        var projectionMatrix = RenderingContext.identityMatrix
        var combinedMatrix = RenderingContext.identityMatrix
        var combinedMatrixIsCurrent = true
        /// IRIS GL's single matrix mode sends only the product; its eye space
        /// is then clip space.
        var combinedMatrixCameAlone = false
        var clipPlanes = [SIMD4<Float>](repeating: SIMD4(0, 0, 0, 0), count: 6)
        var enabledClipPlanes = [Int]()
        var viewportLeft: Float = 0, viewportRight = Float(ExpressGraphicsFrameBuffer.width - 1)
        var viewportBottom: Float = 0, viewportTop = Float(ExpressGraphicsFrameBuffer.height - 1)
        var viewportDepthScale: Float = 0x3f_ffff, viewportDepthCenter: Float = 0x3f_ffff
        /// Window relative, inclusive; 0, 0, 0x7ff, 0x7ff is off.
        var scissorLeft = 0, scissorBottom = 0, scissorRight = 0x7ff, scissorTop = 0x7ff

        var shadesSmoothly = true
        var cullsFrontFaces = false, cullsBackFaces = false
        var frontFacesAreCounterClockwise = true
        /// 1 filled, 2 points, 3 outlines.
        var polygonMode: UInt32 = 1
        var polygonStippleEnabled = false
        var polygonStippleRows = [UInt32](repeating: .max, count: 32)

        var polygonsMayBeConcave = false

        var blendsGenerally = false, blendsWithSourceAlpha = false
        var sourceFactor: UInt32 = 1, destinationFactor: UInt32 = 0
        var dithers = false

        var lineWidth = 1, pointSize = 1
        var linesAreSmooth = false, pointsAreSmooth = false
        var lineStipplePattern: UInt32 = 0xffff
        var lineStippleRepeat = 1
        /// Pixels since the start of the line sequence.
        var lineStippleCounter = 0

        /// The span the next colours are drawn along: biased position, step.
        var spanX: Float = 0, spanY: Float = 0, spanStepX: Float = 1, spanStepY: Float = 0

        /// The Z option's state; drawsIntoDepthPlanes is IRIS GL's zdraw.
        var depthStyle = ExpressGraphicsDepthStyle()
        var readsDepthPlanes = false
        var polygonOffsetFactor: Float = 0, polygonOffsetUnits: Float = 0
        var spanDepth = ExpressGraphicsDepthPlane(depth: 0)

        var evaluators = Evaluators()

        var vertexRoutine: UInt32 = 0
        var assembledVertices = [ClipVertex]()
        var stripVertexCount = 0
        var penPosition: ClipVertex?
        /// The graphics position in object coordinates, for relative moves.
        var graphicsPosition = SIMD4<Float>(0, 0, 0, 1)
        var nextLineIsRelative = false
        /// Window relative; nil when the position was clipped away.
        var characterPosition: CharacterPosition? = CharacterPosition(0, 0)
        var characterDepth: Float = 0
        var rasterColor: SIMD4<Float>?
        var characterRow = 0
        var characterRowHeader: CharacterRowHeader?
        var characterRowWord = 0

        /// The last words of every state command that has no effect here.
        var keptStateWords = [UInt32: [UInt32]]()

        static let identityMatrix: [Float] = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]

        var isColorIndexVisual: Bool { visualType >= 8 }
        /// The current colour, or the colour index carried in red.
        var drawingColor: SIMD4<Float> {
            isColorIndexVisual ? SIMD4(colorIndex, 0, 0, 1) : SIMD4(red, green, blue, alpha)
        }
    }

    var context = RenderingContext()
    /// Set by the board.
    var hasDepthPlanes = false
    private(set) var currentContextIdentifier: UInt32 = 0
    private var parkedContexts = [UInt32: RenderingContext]()

    private(set) var completedCommandCounts = [UInt32: Int]()
    /// Fixed commands that lost their remaining words to another command.
    private(set) var abandonedCommandCount = 0
    var drawnPrimitiveCount = 0

    private var pendingCommandIndex: UInt32?
    private var pendingCommandTotalWordCount = 0
    private var pendingWords = [ReceivedWord]()
    private var portIndex: UInt32?
    private var portWords = [ReceivedWord]()

    var pixelDMAWrite: PixelDMAWrite?
    var pixelWordsForDMARead = [UInt32]()
    var nextPixelWordForDMARead = 0
    /// Pixel words waiting for the command that places them (0x0b2).
    var stagedPixelWords = [UInt32]()

    /// True while data words belong to a command of this interpreter.
    var isWaitingForDataWords: Bool {
        pendingCommandIndex != nil || portTakesDataWords
    }

    /// The value of a parameter pair and the rows of a bitmap may come as
    /// data words.
    private var portTakesDataWords: Bool {
        guard let portIndex, !portWords.isEmpty else { return false }
        return [0x080, 0x069, 0x06a, 0x06c, 0x06d, 0x06e, 0x18c, 0x18d, 0x18e].contains(portIndex & Self.entryMask)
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
        case 0x063, 0x045, 0x062:
            return fifoWordIndex & (useVertexRoutineBit | loadVertexRoutineBit) != 0 || conversion != 0 ? coordinateCount : nil
        case 0x05d, 0x064: return conversion != 0 ? coordinateCount : hasModifiers && fifoWordIndex & Self.integerDataBit == 0 ? nil : 4
        case 0x02a, 0x02c: return conversion == 5 ? 1 : hasModifiers ? nil : 4
        case 0x032: return 2
        case 0x066: return conversion != 0 ? coordinateCount : nil
        case 0x030, 0x0fe: return conversion == 6 ? 1 : nil
        case 0x10d where fifoWordIndex & ~entryMask == integerDataBit: return 3
        case 0x113: return conversion == 3 ? 3 : conversion == 4 ? 4 : 1
        case 0x182: return hasModifiers ? (conversion == 3 ? 3 : conversion == 4 ? 4 : 1) : nil
        default: break
        }
        guard !hasModifiers else { return nil }
        switch entry {
        case 0x036, 0x037, 0x038, 0x03a: return 16
        case 0x039: return 9
        case 0x035, 0x10d: return 3
        case 0x069, 0x06c: return 13
        case 0x029: return 6
        case 0x088: return 7
        case 0x089: return 3
        case 0x08a: return 4
        case 0x08b: return 5
        case 0x08c: return 6
        case 0x08e, 0x091, 0x092, 0x093, 0x09b: return 1
        case 0x095, 0x096, 0x097: return 2
        case 0x18c: return 15
        case 0x18d: return 23
        case 0x18e: return 39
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
        if modifiers == integerDataBit, ![0x033, 0x034, 0x052, 0x053].contains(entry) { return nil }
        switch entry {
        case 0x003, 0x004, 0x005, 0x006, 0x009, 0x00a, 0x00d, 0x00e, 0x010, 0x011, 0x012, 0x013, 0x014, 0x015,
             0x018, 0x019, 0x01a, 0x01b, 0x01c, 0x01e, 0x020, 0x021, 0x022, 0x024, 0x026, 0x027,
             0x041, 0x042, 0x044, 0x04b, 0x05b, 0x068, 0x082, 0x083, 0x09e, 0x09f, 0x0a3, 0x0a7, 0x0a8,
             0x00b, 0x00c, 0x01d, 0x02d, 0x043, 0x05c, 0x05e, 0x0b1, 0x0b3,
             0x087, 0x08d, 0x08f, 0x090, 0x094, 0x098, 0x099, 0x09a, 0x09c, 0x09d,
             0x0bc, 0x0bd, 0x0cd, 0x0ce, 0x0cf, 0x0e9, 0x0ea, 0x107, 0x18f, 0x0e2, 0x0e3, 0x0e6, 0x0f6, 0x108, 0x1a4, 0x1e7,
             0x03e, 0x0a9, 0x0aa, 0x0ab, 0x0d1:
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
        case 0x025, 0x03d, 0x0bb, 0x0d0: return 3
        case 0x0a0: return modifiers == 0x6800 ? 3 : 6
        case 0x034, 0x03c, 0x052, 0x053, 0x104, 0x105, 0x0d7: return 4
        case 0x033: return 8
        case 0x02f, 0x0b2: return 5
        case 0x00f, 0x03b, 0x0ac, 0x0ad, 0x0b5, 0x0b8, 0x0ba: return 7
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
            if portTakesDataWords, let port = portIndex {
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
            // As OpenGL has it, the largest integer is 1. IRIX 5.3's
            // glNormal3b and glNormal3s send floating-point words here, too;
            // what the board makes of those is not known.
            if words[0].isInteger { context.normal /= 2_147_483_648 }
            context.irisColorOverridesLighting = false
        case 0x080:
            let parameter = Int(words[0].number), value = words[1].number
            context.lightParameters[parameter] = value
            if parameter == 5 { context.selectedLight = min(7, max(0, Int(value))) }
            if parameter == 6 { context.lights[context.selectedLight].next = Int(value) }
            if parameter == 7 {
                context.tableTarget = Int(value)
                context.lightingTables[context.tableTarget] = []
            }
            if parameter == 31 {
                // The light that owns the next spot table; -1: the selected
                // light has none.
                if (0..<8).contains(Int(value)) { context.lights[Int(value)].isSpot = true }
                else { context.lights[context.selectedLight].isSpot = false }
            }
            if parameter == 29 || parameter == 30 {
                let owner = Int(context.lightParameters[31] ?? -1)
                if (0..<8).contains(owner) {
                    if parameter == 29 { context.lights[owner].spotScale = value } else { context.lights[owner].spotStart = value }
                }
            }
        case 0x085:
            context.lightModel[Int(words[0].number)] = words[1].number
        case 0x074, 0x086:
            // A table sent again without naming it starts over.
            let limit = entry == 0x074 ? 128 : 32
            if (context.lightingTables[context.tableTarget]?.count ?? 0) >= limit { context.lightingTables[context.tableTarget] = [] }
            context.lightingTables[context.tableTarget, default: []].append(words[0].number)
        case 0x0e5:
            context.lights[context.selectedLight].ambient = SIMD3(words[0].number, words[1].number, words[2].number)
        case 0x084:
            context.lights[context.selectedLight].spotDirection = SIMD3(words[0].number, words[1].number, words[2].number)
        case 0x109:
            context.lights[context.selectedLight].attenuation = SIMD3(words[0].number, words[1].number, words[2].number)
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
            context.combinedMatrixCameAlone = true
        case 0x037:
            context.modelViewMatrix = words.map { Float(bitPattern: $0.value) }
            context.combinedMatrixIsCurrent = false
            context.combinedMatrixCameAlone = false
        case 0x038:
            context.projectionMatrix = words.map { Float(bitPattern: $0.value) }
            context.combinedMatrixIsCurrent = false
        case 0x030, 0x0fe:
            context.colorIndex = words[0].number
        case 0x113, 0x182:
            // Integer components arrive scaled to 0...255.
            func component(_ word: ReceivedWord) -> Float { word.isInteger ? word.number / 255 : word.number }
            if conversion == 3 || conversion == 4 {
                setCurrentColor(SIMD4(component(words[0]), component(words[1]), component(words[2]),
                                      conversion == 4 ? component(words[3]) : 1), overridesLighting: entry == 0x113)
            } else {
                // One packed word: IRIS GL keeps red in the low byte, OpenGL in the high one.
                let packed = words[0].value
                func byte(_ shift: UInt32) -> Float { Float((packed >> shift) & 0xff) / 255 }
                setCurrentColor(entry == 0x113 ? SIMD4(byte(0), byte(8), byte(16), byte(24))
                                               : SIMD4(byte(24), byte(16), byte(8), byte(0)), overridesLighting: entry == 0x113)
            }
        case 0x088:
            if !setEvaluatorMap(words: words) { abandonedCommandCount += 1 }
        case 0x089, 0x08a, 0x08b, 0x08c:
            setEvaluatorPoint(words: words)
        case 0x08e: context.evaluators.edges.second = words[0].number
        case 0x091, 0x092: drawEvaluatedEdgePair(u: words[0].number, frameBuffer: &frameBuffer)
        case 0x093: startVertexRoutine(0x065, frameBuffer: &frameBuffer)
        case 0x095, 0x096, 0x097: drawEvaluatedPoint(u: words[0].number, v: words[1].number, frameBuffer: &frameBuffer)
        case 0x09b: drawEvaluatedPoint(u: words[0].number, v: 0, frameBuffer: &frameBuffer)
        case 0x063, 0x045:
            let (x, y, z, w) = coordinates()
            if entry == 0x045 { context.graphicsPosition = SIMD4(x, y, z, w) }
            receiveVertex(transform(x, y, z, w), frameBuffer: &frameBuffer)
        case 0x062:
            let (x, y, z, w) = coordinates()
            context.graphicsPosition = SIMD4(x, y, z, w)
            drawPoint(transform(x, y, z, w), frameBuffer: &frameBuffer)
        case 0x064, 0x05d:
            // 0x064, and 0x05d after 0x05c or 0x05e, step from the graphics
            // position; 0x05d alone has four coordinates.
            if entry == 0x064 || context.nextLineIsRelative {
                context.nextLineIsRelative = false
                context.graphicsPosition += SIMD4(words[0].number, words[1].number, words[2].number, words[3].number)
            } else {
                let (x, y, z, w) = coordinates()
                context.graphicsPosition = SIMD4(x, y, z, w)
            }
            let position = context.graphicsPosition
            let vertex = transform(position.x, position.y, position.z, position.w)
            if entry == 0x064 {
                receiveVertex(vertex, frameBuffer: &frameBuffer)
                break
            }
            // A line from the pen to this point, which becomes the pen.
            if let pen = context.penPosition { drawLine(from: pen, to: vertex, frameBuffer: &frameBuffer) }
            context.penPosition = vertex
        case 0x066:
            let (x, y, z, w) = coordinates()
            setCharacterPosition(transform(x, y, z, w))
            context.rasterColor = nil
        case 0x029:
            (context.spanX, context.spanStepX) = (words[0].number, words[1].number)
            (context.spanY, context.spanStepY) = (words[2].number, words[3].number)
            let z = words[4].number, step = words[5].number
            let left = Float(context.windowOriginX + Self.pixel(context.spanX) - 6144)
            let bottom = Float(context.windowOriginY + Self.pixel(context.spanY) - 6144)
            context.spanDepth = ExpressGraphicsDepthPlane(
                originX: left + 0.5, originY: bottom + 0.5, depth: z, slopeX: context.spanStepX != 0 ? step / context.spanStepX : 0,
                slopeY: context.spanStepX == 0 && context.spanStepY != 0 ? step / context.spanStepY : 0,
                lowest: -Float.infinity, highest: Float.infinity)
        case 0x02a, 0x02c:
            // One pixel of a span the library has textured or smoothed.
            let color: SIMD4<Float>
            if conversion == 5 {
                func byte(_ shift: UInt32) -> Float { Float((words[0].value >> shift) & 0xff) / 255 }
                color = SIMD4(byte(0), byte(8), byte(16), byte(24))
            } else {
                color = SIMD4(words[0].number, words[1].number, words[2].number, words[3].number)
            }
            let x = context.windowOriginX + Self.pixel(context.spanX) - 6144, y = context.windowOriginY + Self.pixel(context.spanY) - 6144
            trackScreenBox(left: x, bottom: y, right: x + 1, top: y + 1)
            drawPixel(x: x, y: y, color: color, depth: context.spanDepth, frameBuffer: &frameBuffer)
            stepSpan()
            frameBuffer.noteChange()
        case 0x18c, 0x18d, 0x18e:
            drawRasterBitmap(words: words, frameBuffer: &frameBuffer)
        case 0x069, 0x06a, 0x06c, 0x06d, 0x06e:
            drawCharacter(entry: entry, words: words.map { $0.value }, frameBuffer: &frameBuffer)
        default:
            // Normals, matrices and parameters of what is not modelled.
            context.keptStateWords[entry] = words.map { $0.value }
        }
    }

    /// IRIS GL's colour lies over the lighting until the next normal.
    mutating func setCurrentColor(_ value: SIMD4<Float>, overridesLighting: Bool) {
        (context.red, context.green, context.blue, context.alpha) = (value.x, value.y, value.z, value.w)
        let tracking = context.keptStateWords[0x081] ?? [0, 0, 0]
        context.irisColorOverridesLighting = overridesLighting && tracking[0] == 0
        guard tracking[2] != 0 else { return }
        let token: UInt32
        switch tracking[0] {
        case 1: token = 0x076
        case 2, 5: token = 0x078
        case 3: token = 0x07a
        case 4: token = 0x07c
        default: return
        }
        let color = [value.x.bitPattern, value.y.bitPattern, value.z.bitPattern, value.w.bitPattern]
        for face in 0...1 where tracking[1] == UInt32(face) || tracking[1] == 2 {
            context.keptStateWords[token + UInt32(face)] = color
            if tracking[0] == 5 { context.keptStateWords[0x07a + UInt32(face)] = color }
        }
    }

    /// A new vertex routine: what was assembled so far is finished.
    private mutating func startVertexRoutine(_ entry: UInt32, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        finishAssembledPrimitive(frameBuffer: &frameBuffer)
        context.vertexRoutine = entry
        context.assembledVertices.removeAll(keepingCapacity: true)
        context.stripVertexCount = 0
        context.lineStippleCounter = 0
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
            startVertexRoutine(entry, frameBuffer: &frameBuffer)
            return .accepted
        }
        let mailbox = Self.readbackMailboxSharedMemoryWord
        switch entry {
        case 0x02b:
            // Captured IRIX 5.3 fragment: biased window coordinates, Z, then float RGBA.
            let x = context.windowOriginX + words[0].integer - 6144, y = context.windowOriginY + words[1].integer - 6144
            trackScreenBox(left: x, bottom: y, right: x + 1, top: y + 1)
            drawPixel(x: x, y: y,
                      color: SIMD4(words[3].number, words[4].number, words[5].number, words[6].number),
                      depth: ExpressGraphicsDepthPlane(depth: words[2].number), frameBuffer: &frameBuffer)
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
            context.characterRowHeader = CharacterRowHeader(width: width, height: height,
                originX: Int(Int16(truncatingIfNeeded: words[1].value >> 16)),
                originY: Int(Int16(truncatingIfNeeded: words[1].value)), wordCount: count)
        case 0x071:
            guard let row = context.characterRowHeader else {
                // Outside a glyph these are the words of a pixel rectangle.
                if stagedPixelWords.count < 4096 { stagedPixelWords += words.map { $0.value } }
                return .accepted
            }
            if let position = context.characterPosition, context.characterRow < row.height {
                let left = context.windowOriginX + position.x - row.originX
                let y = context.windowOriginY + position.y - row.originY + context.characterRow
                trackScreenBox(left: left, bottom: y, right: left + row.width, top: y + 1)
            }
            if let renderer = frameBuffer.renderer {
                // The words that hold pixels, as one row of a bitmap.
                let drawn = words.prefix(max(0, row.wordCount - context.characterRowWord)).map { $0.value }
                if !drawn.isEmpty, context.characterRow < row.height, let position = context.characterPosition {
                    let rowLeft = context.windowOriginX + position.x - row.originX
                    let left = rowLeft + context.characterRowWord * 32
                    let y = context.windowOriginY + position.y - row.originY + context.characterRow
                    record(.bitmap, left: left, bottom: y, right: min(left + drawn.count * 32, rowLeft + row.width), top: y + 1,
                           color: context.drawingColor, data: drawn,
                           parameters: [Self.word(left), Self.word(y), UInt32(drawn.count), 1], depth: characterDepth, renderer: renderer)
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
                    for bit in 0..<32 where column + bit < row.width && word.value & (0x8000_0000 >> UInt32(bit)) != 0 {
                        drawPixel(x: left + column + bit, y: y, color: context.drawingColor, depth: characterDepth, frameBuffer: &frameBuffer)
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
                context.characterPosition = CharacterPosition(position.x + Int(Int16(truncatingIfNeeded: words[0].value >> 16)),
                                             position.y + Int(Int16(truncatingIfNeeded: words[0].value)))
            }
            context.characterRowHeader = nil
            drawnPrimitiveCount += 1
        case 0x0b5, 0x0b8:
            return startPixelDMAWrite(words: words, isZoomed: entry == 0x0b8) ? .accepted : .rejected
        case 0x0ac:
            return startPixelDMARead(words: words, frameBuffer: frameBuffer) ? .accepted : .rejected
        case 0x0b1, 0x0b3:
            stagedPixelWords.removeAll(keepingCapacity: true)
        case 0x0b2:
            return drawStagedPixels(words: words, frameBuffer: &frameBuffer) ? .accepted : .rejected
        case 0x0ba:
            copyPixels(words: words, frameBuffer: &frameBuffer)
        case 0x03d:
            setScreenBox(words: words.map { $0.value })
        case 0x03e:
            return .completed(sharedMemoryWords: screenBox.enumerated().map { (mailbox + $0.offset, Self.word($0.element)) },
                              raisesFinishFlagThree: false)
        case 0x02d:
            stepSpan()
        case 0x025:
            context.blendsGenerally = words[0].value & 1 != 0
            (context.sourceFactor, context.destinationFactor) = (words[1].value & 7, words[2].value & 7)
        case 0x026: context.blendsWithSourceAlpha = words[0].value & 1 != 0
        case 0x011: context.dithers = words[0].value & 1 != 0
        case 0x016: context.lineStipplePattern = words[0].value & 0xffff
        case 0x017: context.lineWidth = max(1, min(words[0].integer, 256))
        case 0x018: context.lineStippleRepeat = max(1, min(words[0].integer, 256))
        case 0x18f: context.pointSize = max(1, min(words[0].integer, 256))
        case 0x021: context.pointsAreSmooth = words[0].value & 1 != 0
        case 0x022: context.linesAreSmooth = words[0].value & 1 != 0
        case 0x01d: context.polygonsMayBeConcave = words[0].value & 1 != 0
        case 0x02e:
            let plane = words[1].integer
            guard (0..<6).contains(plane) else { return .rejected }
            context.enabledClipPlanes.removeAll { $0 == plane }
            if words[0].value & 1 != 0 { context.enabledClipPlanes.append(plane) }
        case 0x02f:
            guard (0..<6).contains(words[0].integer) else { return .rejected }
            context.clipPlanes[words[0].integer] = SIMD4(words[1].number, words[2].number, words[3].number, words[4].number)
        case 0x05c, 0x05e:
            // A relative move or draw follows; a move lifts the pen.
            context.nextLineIsRelative = true
            if entry == 0x05c { context.penPosition = nil; context.lineStippleCounter = 0 }
        case 0x105:
            setCharacterPosition(transform(words[0].number, words[1].number, words[2].number, words[3].number))
            context.rasterColor = context.drawingColor
        case 0x106:
            // Window coordinates with the libraries' bias of 6144; colours
            // scaled by 255/256.
            context.characterPosition = words[0].value & 1 == 0 ? nil
                : CharacterPosition(Self.pixel(words[1].number) - 6144, Self.pixel(words[2].number) - 6144)
            context.characterDepth = words[3].number
            context.rasterColor = SIMD4(words[6].number, words[7].number, words[8].number, words[9].number)
        case 0x1e5:
            setWindow(words: words.map { $0.value })
        case 0x03b:
            (context.viewportLeft, context.viewportRight) = (words[1].number, words[2].number)
            (context.viewportBottom, context.viewportTop) = (words[3].number, words[4].number)
            (context.viewportDepthScale, context.viewportDepthCenter) = (words[5].number, words[6].number)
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
        case 0x009: context.readsDepthPlanes = words[0].value != 0
        case 0x00a: context.depthStyle.depthWriteMask = words[0].value & 0xff_ffff
        case 0x00d: context.depthStyle.drawsIntoDepthPlanes = words[0].value & 1 != 0
        case 0x00e: context.depthStyle.hasStencilPlanes = words[0].value != 0
        case 0x00f:
            context.depthStyle.testsStencil = words[0].value & 1 != 0
            (context.depthStyle.stencilReference, context.depthStyle.stencilFunction) = (words[1].value, words[2].value)
            context.depthStyle.stencilMask = words[3].value
            (context.depthStyle.stencilFailOperation, context.depthStyle.depthFailOperation) = (words[4].value, words[5].value)
            context.depthStyle.passOperation = words[6].value
        case 0x010: context.depthStyle.stencilWriteMask = words[0].value & 15
        case 0x014: context.depthStyle.testsDepth = words[0].value & 1 != 0
        case 0x024: context.depthStyle.depthFunction = words[0].value & 7
        case 0x0e4: (context.polygonOffsetFactor, context.polygonOffsetUnits) = (words[0].number, words[1].number)
        case 0x09f:
            // IRIS GL's zclear: the farthest depth, into the named planes.
            clearDepthPlanes(depth: 0x7f_ffff, writeMask: words[0].value, frameBuffer: &frameBuffer)
        case 0x0a1:
            var style = ExpressGraphicsDepthStyle()
            style.clearsStencil = true
            (style.stencilReference, style.stencilWriteMask) = (words[0].value & 15, words[1].value & 15)
            if context.depthStyle.hasStencilPlanes { clearDepthOrStencil(depthStyle: style, frameBuffer: &frameBuffer) }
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
            clearWindow(context.drawingColor, frameBuffer: &frameBuffer)
        case 0x104, 0x0a0:
            // Clear colour as three components, or one colour index. The longer
            // form goes on with a depth and the colour planes to clear.
            if entry == 0x0a0 {
                clearDepthPlanes(depth: Float(words[words.count - 2].integer), writeMask: context.depthStyle.depthWriteMask,
                                 frameBuffer: &frameBuffer)
                guard words[words.count - 1].value & 0x00ff_ffff != 0 else { break }
            }
            if fifoWordIndex == 0x68a0 {
                let packed = words[0].value
                func byte(_ shift: UInt32) -> Float { Float((packed >> shift) & 0xff) / 255 }
                clearWindow(SIMD4(byte(0), byte(8), byte(16), 1), frameBuffer: &frameBuffer)
            } else if fifoWordIndex & ~Self.entryMask != 0 {
                clearWindow(SIMD4(words[0].number, 0, 0, 1), frameBuffer: &frameBuffer)
            } else {
                clearWindow(SIMD4(words[0].number, words[1].number, words[2].number, 1), frameBuffer: &frameBuffer)
            }
        case 0x044, 0x1a4:
            // A polygon starts; its vertex routine follows.
            context.assembledVertices.removeAll(keepingCapacity: true)
        case 0x041, 0x042, 0x168, 0x057, 0x0f1, 0x04a, 0x0f4, 0x051, 0x0fc, 0x0fd:
            break // The vertex routine that follows closes the primitive.
        case 0x05a:
            closeLineLoop(frameBuffer: &frameBuffer)
        case 0x087, 0x09d: context.evaluators = Evaluators()
        case 0x08d: context.evaluators.mapBeingSent = nil
        case 0x08f:
            let edges = context.evaluators.edges
            context.evaluators.edges = .init(first: edges.second, second: edges.first)
        case 0x09a: startVertexRoutine(0x056, frameBuffer: &frameBuffer)
        case 0x090, 0x094: startVertexRoutine(0x047, frameBuffer: &frameBuffer)
        case 0x099, 0x09c: startVertexRoutine(0x065, frameBuffer: &frameBuffer)
        case 0x04b, 0x098:
            // Exchange the two vertices a triangle mesh keeps.
            let count = context.assembledVertices.count
            if count >= 2 {
                context.assembledVertices.swapAt(count - 1, count - 2)
                context.stripVertexCount ^= 1
            }
        case 0x05b:
            context.penPosition = nil
            context.lineStippleCounter = 0
        case 0x052, 0x053:
            drawScreenBox(words: words, isFilled: entry == 0x053, frameBuffer: &frameBuffer)
        case 0x0d0:
            context.characterPosition = CharacterPosition(words[0].integer - context.windowOriginX, words[1].integer - context.windowOriginY)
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
                : [context.red, context.green, context.blue].map { ExpressGraphicsFragmentStyle.eightBitComponent($0) << 11 }
            return .completed(sharedMemoryWords: values.enumerated().map { (mailbox + $0.offset, $0.element) },
                              raisesFinishFlagThree: false)
        case 0x0e9, 0x107:
            // The current colour, or the raster position's, as numbers.
            let color = entry == 0x107 ? context.rasterColor ?? context.drawingColor : context.drawingColor
            return .completed(sharedMemoryWords: (0..<4).map { (mailbox + $0, color[$0].bitPattern) }, raisesFinishFlagThree: false)
        case 0x0ea:
            return .completed(sharedMemoryWords: (0..<3).map { (mailbox + $0, context.normal[$0].bitPattern) },
                              raisesFinishFlagThree: false)
        case 0x0ce:
            // getgpos: the graphics position in clip coordinates.
            let position = context.graphicsPosition
            let vertex = transform(position.x, position.y, position.z, position.w)
            let values = [vertex.x, vertex.y, vertex.z, vertex.w]
            return .completed(sharedMemoryWords: values.enumerated().map { (mailbox + $0.offset, $0.element.bitPattern) },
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
            return ScreenPiece(left: Int(horizontal & 0x7ff), bottom: Int(vertical & 0x3ff),
                               right: Int((horizontal >> 11) & 0x7ff) + 1, top: Int((vertical >> 10) & 0x3ff) + 1)
        }
    }

    // MARK: Screen box

    /// IRIS GL's scrbox: 0x03d has 1 to follow what is drawn or 0 to stop,
    /// then the limits to start from, right << 11 | left and top << 10 |
    /// bottom. Kept among the state words as the first word and the left,
    /// bottom, right and top pixel, window relative.
    private mutating func setScreenBox(words: [UInt32]) {
        context.keptStateWords[0x03d] = [words[0], words[1] & 0x7ff, words[2] & 0x3ff, (words[1] >> 11) & 0x7ff, (words[2] >> 10) & 0x3ff]
    }

    /// Left, bottom, right, top; the first beyond the third while nothing has been drawn.
    private var screenBox: [Int] {
        context.keptStateWords[0x03d]?.dropFirst().map { Int(Int32(bitPattern: $0)) }
            ?? [ExpressGraphicsFrameBuffer.width - 1, ExpressGraphicsFrameBuffer.height - 1, 0, 0]
    }

    /// The pixels a shape can cover on the screen, right and top exclusive.
    /// The window and the scissor cut them; other tests do not matter.
    mutating func trackScreenBox(left: Int, bottom: Int, right: Int, top: Int) {
        guard context.keptStateWords[0x03d]?.first == 1 else { return }
        let box = drawableBox
        let left = max(left, box.left), bottom = max(bottom, box.bottom), right = min(right, box.right), top = min(top, box.top)
        guard left < right, bottom < top else { return }
        let old = screenBox, x = context.windowOriginX, y = context.windowOriginY
        context.keptStateWords[0x03d] = [1, Self.word(min(old[0], left - x)), Self.word(min(old[1], bottom - y)),
                                         Self.word(max(old[2], right - 1 - x)), Self.word(max(old[3], top - 1 - y))]
    }

    /// The pixels whose centres can lie in a polygon.
    private mutating func trackScreenBox(of vertices: [WindowVertex]) {
        guard context.keptStateWords[0x03d]?.first == 1 else { return }
        let x = vertices.map { $0.x }, y = vertices.map { $0.y }
        func edge(_ value: Float) -> Int { Int(max(-16384, min(16384, (value - 0.5).rounded(.up)))) }
        trackScreenBox(left: edge(x.min()!), bottom: edge(y.min()!), right: edge(x.max()!), top: edge(y.max()!))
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

    var fragmentStyle: ExpressGraphicsFragmentStyle {
        // 0x026 alone means source alpha over one minus it.
        let blends = context.blendsWithSourceAlpha || context.blendsGenerally
        return ExpressGraphicsFragmentStyle(
            visualType: context.visualType, auxiliaryPlaneWriteMask: context.auxiliaryPlaneWriteMask,
            colorPlaneWriteMask: context.colorPlaneWriteMasksBySwapState[context.swapState], blends: blends,
            sourceFactor: context.blendsWithSourceAlpha ? 4 : context.sourceFactor,
            destinationFactor: context.blendsWithSourceAlpha ? 5 : context.destinationFactor, dithers: context.dithers)
    }

    /// What a pixel read returns for a frame buffer word in the current
    /// visual (iris-gr2 hq2.rs ReadDecode): a colour as alpha 0xff, blue,
    /// green and red bytes, narrower components widened; a colour index as
    /// it is. Visuals with two buffers read the one 0x10a names, the front
    /// one without it. Widening three, two and one bit components by
    /// repetition and the overlay and popup values are model choices.
    func readPixelValue(ofFrameBufferWord word: UInt32) -> UInt32 {
        let buffer = (UInt32(context.swapState) ^ (context.keptStateWords[0x10a]?.last ?? 0)) & 1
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
        default:
            return 0xff00_0000 | ExpressGraphicsFragmentStyle.color(ofFrameBufferWord: word, visualType: context.visualType,
                                                                    buffer: buffer)
        }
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

    private var characterDepth: ExpressGraphicsDepthPlane { ExpressGraphicsDepthPlane(depth: context.characterDepth) }

    static func word(_ value: Int) -> UInt32 { UInt32(truncatingIfNeeded: value) }

    /// Bounds in screen pixels, right and top exclusive. Shapes that work out
    /// their own colours pass none and always go through the fragment style.
    func record(_ kind: ExpressGraphicsMetalRenderer.Kind, left: Int, bottom: Int, right: Int, top: Int,
                color: SIMD4<Float>?, stippled: Bool = false, clears: Bool = false, data: [UInt32] = [],
                parameters: [UInt32] = [], depth: ExpressGraphicsDepthPlane? = nil, content: Content = .primitive,
                renderer: ExpressGraphicsMetalRenderer) {
        let box = drawableBox
        var style = fragmentStyle
        if clears { style.blends = false }
        let depthStyle = depthStyle(for: depth, content: content), writeMask = content == .depthRectangle ? 0 : style.writeMask
        let usesStyle = color == nil || style.dependsOnPixel
        let packed = color.map { style.packed($0) } ?? 0
        let stipple = stippled && context.polygonStippleEnabled
            ? [Self.word(context.windowOriginX), Self.word(context.windowOriginY)] + context.polygonStippleRows : []
        renderer.draw(kind, left: max(left, box.left), bottom: max(bottom, box.bottom), right: min(right, box.right),
                      top: min(top, box.top), source: usesStyle ? packed : style.planes(packed), writeMask: writeMask,
                      rasterOperation: context.logicOperation, clip: visibilityWords, stipple: stipple, data: data,
                      parameters: parameters, style: usesStyle ? style.shaderWord : 0,
                      depthStyle: depthStyle?.shaderWords ?? [], depthPlane: depthStyle == nil ? [] : (depth ?? .init(depth: 0)).shaderWords)
    }

    /// The pixels a polygon can cover, for its record's bounds.
    private static func bounds(_ vertices: [WindowVertex]) -> (left: Int, bottom: Int, right: Int, top: Int) {
        let x = vertices.map { $0.x }, y = vertices.map { $0.y }
        return (Int(x.min()!.rounded(.down)), Int(y.min()!.rounded(.down)), Int(x.max()!.rounded(.up)), Int(y.max()!.rounded(.up)))
    }

    /// What a drawn run is made of. IRIS GL's pixmode(3G): the colours of a
    /// pixel rectangle have no depth, but the stencil can hold them back;
    /// one of depths leaves the picture alone.
    enum Content { case primitive, colorRectangle, depthRectangle }

    /// What the Z option does to a primitive; nil when nothing. Clears are
    /// not tested.
    private func depthStyle(for depth: ExpressGraphicsDepthPlane?, content: Content = .primitive) -> ExpressGraphicsDepthStyle? {
        guard hasDepthPlanes else { return nil }
        var style = context.depthStyle
        switch content {
        case .depthRectangle:
            style.drawsIntoDepthPlanes = false
            // Without the test every depth is stored. zbuffer(FALSE) also
            // sends a write mask of 0, which must not stop them.
            if !style.testsDepth {
                style.testsDepth = true
                style.depthFunction = 7
                if style.depthWriteMask == 0 { style.depthWriteMask = 0xff_ffff }
            }
        case .colorRectangle:
            style.testsDepth = false
            if style.drawsIntoDepthPlanes { style.testsStencil = false }
        case .primitive:
            if depth == nil || style.drawsIntoDepthPlanes { style.testsDepth = false; style.testsStencil = false }
        }
        style.testsStencil = style.testsStencil && style.hasStencilPlanes
        return style.isActive ? style : nil
    }

    func drawRun(y: Int, fromX: Int, toX: Int, color: SIMD4<Float>, stippled: Bool = false, clears: Bool = false,
                 depth: ExpressGraphicsDepthPlane? = nil, content: Content = .primitive, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let box = drawableBox
        guard y >= box.bottom, y < box.top else { return }
        let firstX = max(fromX, box.left), endX = min(toX, box.right)
        guard firstX < endX else { return }
        var style = fragmentStyle
        if clears { style.blends = false }
        let packed = style.packed(color), dependsOnPixel = style.dependsOnPixel
        let depthStyle = depthStyle(for: depth, content: content), writeMask = content == .depthRectangle ? 0 : style.writeMask
        if let renderer = frameBuffer.renderer {
            if endX == firstX + 1, !stippled {
                renderer.drawPixel(x: firstX, y: y, source: dependsOnPixel ? packed : style.planes(packed), writeMask: writeMask,
                                   rasterOperation: context.logicOperation, clip: visibilityWords,
                                   style: dependsOnPixel ? style.shaderWord : 0, depthStyle: depthStyle?.shaderWords ?? [],
                                   depthPlane: depthStyle == nil ? [] : (depth ?? .init(depth: 0)).shaderWords)
            } else {
                record(.box, left: firstX, bottom: y, right: endX, top: y + 1, color: color, stippled: stippled, clears: clears,
                       depth: depth, content: content, renderer: renderer)
            }
            return
        }
        let planes = style.planes(packed)
        for x in firstX..<endX where hasSimpleVisibility || isVisibleInsideDrawableBox(x: x, y: y, frameBuffer: frameBuffer) {
            if stippled && !polygonStippleAllows(x: x, y: y) { continue }
            if let depthStyle {
                var word = frameBuffer.depthWord(x: x, y: y)
                let isDrawn = depthStyle.passes(depth: depth?.depth(x: x, y: y) ?? 0, word: &word)
                if depthStyle.drawsIntoDepthPlanes {
                    let source = dependsOnPixel ? style.finished(packed, over: word, x: x, y: y) : planes
                    let result = ExpressGraphicsFrameBuffer.rasterOperationResult(context.logicOperation, source: source, destination: word)
                    let mask = depthStyle.depthWriteMask & depthStyle.depthPlaneMask
                    word = word & ~mask | result & mask
                }
                frameBuffer.storeDepthWord(word, x: x, bottomUpY: y)
                guard isDrawn, writeMask != 0 else { continue }
            }
            let source = dependsOnPixel ? style.finished(packed, over: frameBuffer.pixelWord(x: x, y: y), x: x, y: y) : planes
            frameBuffer.combinePixel(x: x, bottomUpY: y, source: source, writeMask: writeMask,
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

    func drawPixel(x: Int, y: Int, color: SIMD4<Float>, depth: ExpressGraphicsDepthPlane? = nil,
                   frameBuffer: inout ExpressGraphicsFrameBuffer) {
        drawRun(y: y, fromX: x, toX: x + 1, color: color, depth: depth, frameBuffer: &frameBuffer)
    }

    /// A clear is dithered but never blended.
    private mutating func clearWindow(_ color: SIMD4<Float>, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let box = drawableBox
        guard box.left < box.right, box.bottom < box.top else { return }
        frameBuffer.noteChange()
        drawnPrimitiveCount += 1
        if let renderer = frameBuffer.renderer {
            record(.box, left: box.left, bottom: box.bottom, right: box.right, top: box.top, color: color, clears: true,
                   renderer: renderer)
            return
        }
        for y in box.bottom..<box.top {
            drawRun(y: y, fromX: box.left, toX: box.right, color: color, clears: true, frameBuffer: &frameBuffer)
        }
    }

    private mutating func clearDepthPlanes(depth: Float, writeMask: UInt32, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        var style = ExpressGraphicsDepthStyle()
        style.clearsDepth = true
        style.hasStencilPlanes = context.depthStyle.hasStencilPlanes
        // OpenGL names 23 planes; the sign must not outlive an IRIS GL depth.
        style.depthWriteMask = writeMask & 0xff_ffff == 0x7f_ffff ? 0xff_ffff : writeMask & 0xff_ffff
        clearDepthOrStencil(depth: depth, depthStyle: style, frameBuffer: &frameBuffer)
    }

    /// Clears depth or stencil in the part of the window that shows.
    private mutating func clearDepthOrStencil(depth: Float = 0, depthStyle: ExpressGraphicsDepthStyle,
                                              frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let box = drawableBox
        guard hasDepthPlanes, box.left < box.right, box.bottom < box.top else { return }
        let plane = ExpressGraphicsDepthPlane(depth: depth)
        if let renderer = frameBuffer.renderer {
            renderer.draw(.box, left: box.left, bottom: box.bottom, right: box.right, top: box.top, source: 0, writeMask: 0,
                          rasterOperation: 3, clip: visibilityWords, depthStyle: depthStyle.shaderWords, depthPlane: plane.shaderWords)
            return
        }
        for y in box.bottom..<box.top {
            for x in box.left..<box.right where hasSimpleVisibility || isVisibleInsideDrawableBox(x: x, y: y, frameBuffer: frameBuffer) {
                var word = frameBuffer.depthWord(x: x, y: y)
                _ = depthStyle.passes(depth: plane.depth, word: &word)
                frameBuffer.storeDepthWord(word, x: x, bottomUpY: y)
            }
        }
    }

    /// The pixel a coordinate lies in; far outside for what is no position.
    static func pixel(_ value: Float) -> Int { Int(max(-1e6, min(1e6, value.isNaN ? -1e6 : value)).rounded(.down)) }

    private mutating func stepSpan() {
        context.spanX += context.spanStepX
        context.spanY += context.spanStepY
    }

    private mutating func setCharacterPosition(_ vertex: ClipVertex) {
        guard isInsideViewVolume(vertex), let position = windowVertex(of: vertex) else {
            context.characterPosition = nil
            return
        }
        context.characterPosition = CharacterPosition(Int(position.x.rounded(.down)) - context.windowOriginX,
                                     Int(position.y.rounded(.down)) - context.windowOriginY)
        context.characterDepth = position.z
    }

    // MARK: Transformation and clipping

    mutating func transform(_ x: Float, _ y: Float, _ z: Float, _ w: Float) -> ClipVertex {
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
        let position = SIMD4(component(0), component(1), component(2), component(3))
        var eye = position
        if !context.combinedMatrixCameAlone {
            let v = context.modelViewMatrix
            func eyeComponent(_ column: Int) -> Float { x * v[column] + y * v[4 + column] + z * v[8 + column] + w * v[12 + column] }
            eye = SIMD4(eyeComponent(0), eyeComponent(1), eyeComponent(2), eyeComponent(3))
        }
        let colors = vertexColors(eye: eye)
        return ClipVertex(x: position.x, y: position.y, z: position.z, w: position.w, color: colors.front,
                          backColor: colors.back, eye: eye)
    }

    func isInsideViewVolume(_ vertex: ClipVertex) -> Bool {
        vertex.w > 0 && abs(vertex.x) <= vertex.w && abs(vertex.y) <= vertex.w && abs(vertex.z) <= vertex.w
            && context.enabledClipPlanes.allSatisfy { boundaryDistance(vertex, plane: 6 + $0) >= 0 }
    }

    /// The view volume's faces, then the program's own planes.
    private var boundaryPlanes: [Int] { Array(0..<6) + context.enabledClipPlanes.map { 6 + $0 } }

    /// Screen position in pixels, y up, snapped to sixteenths of a pixel.
    private func windowVertex(of vertex: ClipVertex) -> WindowVertex? {
        guard vertex.w > 0 else { return nil }
        let normalizedX = vertex.x / vertex.w, normalizedY = vertex.y / vertex.w
        func snapped(_ value: Float) -> Float { (value * 16).rounded() / 16 }
        let x = Float(context.windowOriginX) + context.viewportLeft
            + (normalizedX + 1) * 0.5 * (context.viewportRight - context.viewportLeft + 1)
        let y = Float(context.windowOriginY) + context.viewportBottom
            + (normalizedY + 1) * 0.5 * (context.viewportTop - context.viewportBottom + 1)
        let windowZ = vertex.z / vertex.w * context.viewportDepthScale + context.viewportDepthCenter
        return WindowVertex(x: snapped(x), y: snapped(y), z: windowZ, color: depthCuedColor(vertex.color, windowZ: windowZ))
    }

    /// Signed distances to the six faces of the view volume, then to the user
    /// planes in eye space; inside is >= 0.
    private func boundaryDistance(_ vertex: ClipVertex, plane: Int) -> Float {
        switch plane {
        case 0: return vertex.w + vertex.x
        case 1: return vertex.w - vertex.x
        case 2: return vertex.w + vertex.y
        case 3: return vertex.w - vertex.y
        case 4: return vertex.w + vertex.z
        case 5: return vertex.w - vertex.z
        default:
            let equation = context.clipPlanes[plane - 6], eye = vertex.eye
            return equation.x * eye.x + equation.y * eye.y + equation.z * eye.z + equation.w * eye.w
        }
    }

    private static func interpolated(_ a: ClipVertex, _ b: ClipVertex, _ t: Float) -> ClipVertex {
        func mix(_ p: Float, _ q: Float) -> Float { p + (q - p) * t }
        return ClipVertex(x: mix(a.x, b.x), y: mix(a.y, b.y), z: mix(a.z, b.z), w: mix(a.w, b.w),
                          color: a.color + (b.color - a.color) * t, backColor: a.backColor + (b.backColor - a.backColor) * t,
                          eye: a.eye + (b.eye - a.eye) * t)
    }

    private func clippedPolygon(_ polygon: [ClipVertex]) -> [ClipVertex] {
        var vertices = polygon
        for plane in boundaryPlanes where vertices.count >= 3 {
            var kept = [ClipVertex]()
            for index in vertices.indices {
                let current = vertices[index], next = vertices[(index + 1) % vertices.count]
                let currentDistance = boundaryDistance(current, plane: plane), nextDistance = boundaryDistance(next, plane: plane)
                if currentDistance >= 0 { kept.append(current) }
                if (currentDistance >= 0) != (nextDistance >= 0) {
                    kept.append(Self.interpolated(current, next, currentDistance / (currentDistance - nextDistance)))
                }
            }
            vertices = kept
        }
        return vertices.count >= 3 ? vertices : []
    }

    private func clippedLine(_ from: ClipVertex, _ to: ClipVertex) -> (ClipVertex, ClipVertex)? {
        var start: Float = 0, end: Float = 1
        for plane in boundaryPlanes {
            let fromDistance = boundaryDistance(from, plane: plane), toDistance = boundaryDistance(to, plane: plane)
            if fromDistance < 0 && toDistance < 0 { return nil }
            if fromDistance < 0 { start = max(start, fromDistance / (fromDistance - toDistance)) }
            if toDistance < 0 { end = min(end, fromDistance / (fromDistance - toDistance)) }
        }
        guard start <= end else { return nil }
        return (Self.interpolated(from, to, start), Self.interpolated(from, to, end))
    }

    // MARK: Primitive assembly

    mutating func receiveVertex(_ vertex: ClipVertex, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        switch context.vertexRoutine {
        case 0x065:
            break // Outside a primitive.
        case 0x123:
            drawPoint(vertex, frameBuffer: &frameBuffer)
        case 0x0eb:
            context.assembledVertices.append(vertex)
            if context.assembledVertices.count == 2 {
                context.lineStippleCounter = 0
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
        guard isInsideViewVolume(vertex), let point = windowVertex(of: vertex) else { return }
        drawDot(point, frameBuffer: &frameBuffer)
        frameBuffer.noteChange()
        drawnPrimitiveCount += 1
    }

    /// A square of whole pixels, or a disc whose edge fades through alpha.
    private mutating func drawDot(_ point: WindowVertex, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let size = context.pointSize, depth = ExpressGraphicsDepthPlane(depth: point.z)
        guard context.pointsAreSmooth, smoothingShows else {
            let left = Int((point.x - Float(size - 1) / 2).rounded(.down)), bottom = Int((point.y - Float(size - 1) / 2).rounded(.down))
            trackScreenBox(left: left, bottom: bottom, right: left + size, top: bottom + size)
            for y in bottom..<(bottom + size) {
                drawRun(y: y, fromX: left, toX: left + size, color: point.color, depth: depth, frameBuffer: &frameBuffer)
            }
            return
        }
        let radius = Float(size) / 2
        trackScreenBox(left: Int((point.x - radius - 0.5).rounded(.down)), bottom: Int((point.y - radius - 0.5).rounded(.down)),
                       right: Int((point.x + radius + 0.5).rounded(.down)) + 1, top: Int((point.y + radius + 0.5).rounded(.down)) + 1)
        for y in Int((point.y - radius - 0.5).rounded(.down))...Int((point.y + radius + 0.5).rounded(.down)) {
            for x in Int((point.x - radius - 0.5).rounded(.down))...Int((point.x + radius + 0.5).rounded(.down)) {
                let dx = Float(x) + 0.5 - point.x, dy = Float(y) + 0.5 - point.y
                let coverage = min(1, max(0, radius + 0.5 - (dx * dx + dy * dy).squareRoot()))
                if coverage > 0 { drawPixel(x: x, y: y, color: covered(point.color, coverage), depth: depth, frameBuffer: &frameBuffer) }
            }
        }
    }

    /// Smoothing works through alpha and blending, or through the low four
    /// bits of a colour index.
    private var smoothingShows: Bool { context.isColorIndexVisual || context.blendsGenerally || context.blendsWithSourceAlpha }

    private func covered(_ color: SIMD4<Float>, _ coverage: Float) -> SIMD4<Float> {
        if context.isColorIndexVisual {
            return SIMD4((color.x / 16).rounded(.down) * 16 + (coverage * 15 + 0.5).rounded(.down), 0, 0, 1)
        }
        return SIMD4(color.x, color.y, color.z, color.w * coverage)
    }

    /// Both end points are drawn. Colours run along the line when shading is
    /// smooth, else the line takes its end point's colour.
    private mutating func drawLine(from: ClipVertex, to: ClipVertex, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        guard var (clippedFrom, clippedTo) = clippedLine(from, to) else { return }
        if !context.shadesSmoothly { clippedTo.color = to.color; clippedFrom.color = to.color }
        guard var start = windowVertex(of: clippedFrom), let end = windowVertex(of: clippedTo) else { return }
        if !context.shadesSmoothly { start.color = end.color }
        drawSegment(start, end, frameBuffer: &frameBuffer)
        frameBuffer.noteChange()
        drawnPrimitiveCount += 1
    }

    /// Steps along the longer side; a wide line repeats each step's pixel
    /// along the shorter one. The Metal shader repeats this arithmetic.
    private mutating func drawSegment(_ start: WindowVertex, _ end: WindowVertex, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let startX = Int(start.x.rounded(.down)), startY = Int(start.y.rounded(.down))
        let endX = Int(end.x.rounded(.down)), endY = Int(end.y.rounded(.down))
        let stepCount = max(abs(endX - startX), abs(endY - startY)), width = context.lineWidth
        guard stepCount <= 4 * ExpressGraphicsFrameBuffer.width else { return }
        let phase = context.lineStippleCounter
        context.lineStippleCounter += stepCount
        let pattern = context.lineStipplePattern, repeatCount = context.lineStippleRepeat
        let isStippled = pattern != 0xffff
        let stipple = [pattern, UInt32(repeatCount), Self.word(phase)]
        func isDrawn(_ step: Int) -> Bool { !isStippled || pattern >> UInt32(((phase + step) / repeatCount) & 15) & 1 != 0 }
        let below = (width - 1) / 2, above = width / 2
        let depth = Self.depthPlane(from: start, to: end)
        let reach = context.linesAreSmooth && smoothingShows ? 1 : 0
        trackScreenBox(left: min(startX, endX) - below - reach, bottom: min(startY, endY) - below - reach,
                       right: max(startX, endX) + above + 1 + reach, top: max(startY, endY) + above + 1 + reach)
        if context.linesAreSmooth, smoothingShows {
            drawSmoothSegment(start, end, stipple: stipple, depth: depth, isDrawn: isDrawn, frameBuffer: &frameBuffer)
            return
        }
        let hasOneColor = start.color == end.color
        if let renderer = frameBuffer.renderer {
            let data = hasOneColor && !isStippled ? [] : Self.words(start.color) + Self.words(end.color) + stipple
            record(.line, left: min(startX, endX) - below, bottom: min(startY, endY) - below, right: max(startX, endX) + above + 1,
                   top: max(startY, endY) + above + 1, color: hasOneColor ? end.color : nil, data: data,
                   parameters: [Self.word(startX), Self.word(startY), Self.word(endX), Self.word(endY), hasOneColor ? 0 : 1,
                                UInt32(width), isStippled ? 1 : 0], depth: depth, renderer: renderer)
            return
        }
        let runsAlongX = abs(endX - startX) == stepCount
        for step in 0...stepCount where isDrawn(step) {
            let t = stepCount == 0 ? 0 : Float(step) / Float(stepCount)
            let x = startX + Int((Float(endX - startX) * t).rounded()), y = startY + Int((Float(endY - startY) * t).rounded())
            let color = hasOneColor ? end.color : start.color + (end.color - start.color) * t
            for across in -below...above {
                drawPixel(x: runsAlongX ? x : x + across, y: runsAlongX ? y + across : y, color: color, depth: depth,
                          frameBuffer: &frameBuffer)
            }
        }
    }

    static func words(_ color: SIMD4<Float>) -> [UInt32] { (0..<4).map { color[$0].bitPattern } }

    /// Every pixel near the line takes the share of it the line covers,
    /// measured along the shorter side.
    private func drawSmoothSegment(_ start: WindowVertex, _ end: WindowVertex, stipple: [UInt32], depth: ExpressGraphicsDepthPlane,
                                   isDrawn: (Int) -> Bool, frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let reach = context.lineWidth / 2 + 2
        let left = Int(min(start.x, end.x).rounded(.down)) - reach, right = Int(max(start.x, end.x).rounded(.down)) + reach + 1
        let bottom = Int(min(start.y, end.y).rounded(.down)) - reach, top = Int(max(start.y, end.y).rounded(.down)) + reach + 1
        if let renderer = frameBuffer.renderer {
            record(.smoothLine, left: left, bottom: bottom, right: right, top: top, color: nil,
                   data: Self.words(start.color) + Self.words(end.color) + stipple
                       + [start.x, start.y, end.x, end.y].map { $0.bitPattern },
                   parameters: [UInt32(context.lineWidth)], depth: depth, renderer: renderer)
            return
        }
        let dx = end.x - start.x, dy = end.y - start.y, runsAlongX = abs(dx) >= abs(dy)
        let length = runsAlongX ? dx : dy, slope = runsAlongX ? dy : dx
        guard length != 0 else { return }
        let box = drawableBox
        for y in max(bottom, box.bottom)..<max(max(bottom, box.bottom), min(top, box.top)) {
            for x in max(left, box.left)..<max(max(left, box.left), min(right, box.right)) {
                let along = Float(runsAlongX ? x : y) + 0.5 - (runsAlongX ? start.x : start.y)
                let t = along / length
                guard t >= 0, t < 1, isDrawn(Int(abs(along))) else { continue }
                let distance = abs(Float(runsAlongX ? y : x) + 0.5 - ((runsAlongX ? start.y : start.x) + slope * t))
                let coverage = min(1, max(0, Float(context.lineWidth) * 0.5 + 0.5 - distance))
                guard coverage > 0 else { continue }
                drawPixel(x: x, y: y, color: covered(start.color + (end.color - start.color) * t, coverage), depth: depth,
                          frameBuffer: &frameBuffer)
            }
        }
    }

    /// A convex polygon. A pixel is filled when its centre lies inside;
    /// spans take their left end and leave their right end.
    private mutating func drawPolygon(_ polygon: [ClipVertex], frameBuffer: inout ExpressGraphicsFrameBuffer) {
        if context.polygonsMayBeConcave, context.polygonMode == 1, polygon.count > 3, let triangles = Self.earTriangles(polygon) {
            for triangle in triangles { drawPolygon(triangle, frameBuffer: &frameBuffer) }
            return
        }
        let clipped = polygon.allSatisfy(isInsideViewVolume) ? polygon : clippedPolygon(polygon)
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
        if context.polygonMode == 1 { trackScreenBox(of: vertices) }
        // The back material shows when the back face does. Colours differ
        // between the faces only with two-sided lighting.
        let showsBackColor = !isFrontFace && zip(clipped, vertices).contains { $0.0.backColor != $0.0.color }
        if showsBackColor { for index in vertices.indices { vertices[index].color = clipped[index].backColor } }
        drawnPrimitiveCount += 1
        defer { frameBuffer.noteChange() }
        switch context.polygonMode {
        case 2:
            for vertex in vertices { drawDot(vertex, frameBuffer: &frameBuffer) }
            return
        case 3:
            context.lineStippleCounter = 0
            for index in vertices.indices {
                let end = vertices[(index + 1) % vertices.count]
                var start = vertices[index]
                start.color = end.color
                drawSegment(start, end, frameBuffer: &frameBuffer)
            }
            return
        default:
            break
        }
        let plane = polygonDepthPlane(vertices)
        if !context.shadesSmoothly {
            var last = polygon[polygon.count - 1]
            if showsBackColor {
                last.color = last.flatBackColor ?? last.backColor
            } else {
                last.color = last.flatColor ?? last.color
                last.color = windowVertex(of: last)?.color ?? last.color
            }
            fillFlat(vertices, color: last.color, depth: plane, frameBuffer: &frameBuffer)
            return
        }
        let last = vertices[vertices.count - 1]
        if vertices.allSatisfy({ $0.color == last.color }) {
            fillFlat(vertices, color: last.color, depth: plane, frameBuffer: &frameBuffer)
        } else {
            // Colours run linearly over each triangle of a fan.
            for index in 1..<(vertices.count - 1) {
                fillShaded([vertices[0], vertices[index], vertices[index + 1]], depth: plane, frameBuffer: &frameBuffer)
            }
        }
    }

    /// Cuts a simple polygon in front of the eye into triangles; nil when it
    /// is convex or cannot be cut. Each keeps the polygon's winding and, last,
    /// the vertex whose colour flat shading takes.
    private static func earTriangles(_ polygon: [ClipVertex]) -> [[ClipVertex]]? {
        guard polygon.allSatisfy({ $0.w > 0 }) else { return nil }
        let points = polygon.map { SIMD2($0.x / $0.w, $0.y / $0.w) }
        func turn(_ a: Int, _ b: Int, _ c: Int) -> Float {
            (points[b].x - points[a].x) * (points[c].y - points[a].y) - (points[b].y - points[a].y) * (points[c].x - points[a].x)
        }
        var area: Float = 0
        for index in points.indices {
            let next = points[(index + 1) % points.count]
            area += points[index].x * next.y - next.x * points[index].y
        }
        guard area != 0 else { return nil }
        let side: Float = area > 0 ? 1 : -1, count = points.count
        guard points.indices.contains(where: { turn($0, ($0 + 1) % count, ($0 + 2) % count) * side < 0 }) else { return nil }
        var remaining = Array(points.indices), triangles = [[ClipVertex]]()
        let flatColor = polygon[count - 1]
        while remaining.count > 3 {
            let ear = remaining.indices.first { index in
                let a = remaining[(index + remaining.count - 1) % remaining.count], b = remaining[index]
                let c = remaining[(index + 1) % remaining.count]
                return turn(a, b, c) * side > 0 && !remaining.contains { other in
                    other != a && other != b && other != c && turn(a, b, other) * side >= 0 && turn(b, c, other) * side >= 0
                        && turn(c, a, other) * side >= 0
                }
            } ?? 0
            let a = remaining[(ear + remaining.count - 1) % remaining.count], c = remaining[(ear + 1) % remaining.count]
            triangles.append([polygon[a], polygon[remaining[ear]], polygon[c]])
            remaining.remove(at: ear)
        }
        triangles.append(remaining.map { polygon[$0] })
        return triangles.map { triangle in
            var colored = triangle
            colored[2].flatColor = flatColor.color
            colored[2].flatBackColor = flatColor.backColor
            return colored
        }
    }

    /// An edge from its lower end: two polygons that share it must round its
    /// crossings alike, or pixels between them are missed or drawn twice.
    private static func upward(_ a: WindowVertex, _ b: WindowVertex) -> (WindowVertex, WindowVertex) { a.y <= b.y ? (a, b) : (b, a) }

    /// The rows whose pixel centres a polygon covers, clipped to the screen.
    private static func coveredRows(_ vertices: [WindowVertex]) -> ClosedRange<Int>? {
        let lowest = vertices.map { $0.y }.min()!, highest = vertices.map { $0.y }.max()!
        let firstRow = max(Int((lowest - 0.5).rounded(.up)), 0)
        let lastRow = min(Int((highest - 0.5).rounded(.up)) - 1, ExpressGraphicsFrameBuffer.height - 1)
        return firstRow <= lastRow ? firstRow...lastRow : nil
    }

    /// The depth along a line, which runs with its longer side.
    private static func depthPlane(from start: WindowVertex, to end: WindowVertex) -> ExpressGraphicsDepthPlane {
        let startX = start.x.rounded(.down), startY = start.y.rounded(.down)
        let dx = end.x.rounded(.down) - startX, dy = end.y.rounded(.down) - startY, dz = end.z - start.z
        let runsAlongX = abs(dx) >= abs(dy)
        return ExpressGraphicsDepthPlane(originX: startX + 0.5, originY: startY + 0.5, depth: start.z,
                                         slopeX: runsAlongX && dx != 0 ? dz / dx : 0, slopeY: runsAlongX ? 0 : dz / dy,
                                         lowest: min(start.z, end.z), highest: max(start.z, end.z))
    }

    private func trianglePlane(_ a: WindowVertex, _ b: WindowVertex, _ c: WindowVertex, lowest: Float, highest: Float)
        -> ExpressGraphicsDepthPlane {
        let area = (b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y)
        let slopeX = area == 0 ? 0 : ((b.z - a.z) * (c.y - a.y) - (c.z - a.z) * (b.y - a.y)) / area
        let slopeY = area == 0 ? 0 : ((c.z - a.z) * (b.x - a.x) - (b.z - a.z) * (c.x - a.x)) / area
        let offset = context.polygonOffsetFactor * max(abs(slopeX), abs(slopeY)) + context.polygonOffsetUnits
        let shift = offset.isFinite ? offset : 0
        return ExpressGraphicsDepthPlane(originX: a.x, originY: a.y, depth: a.z + shift, slopeX: slopeX, slopeY: slopeY,
                                         lowest: lowest + shift, highest: highest + shift)
    }

    /// One plane for a polygon, so that every way of filling it gives the
    /// same depths; nil when it is not flat and its triangles need their own.
    private func polygonDepthPlane(_ vertices: [WindowVertex]) -> ExpressGraphicsDepthPlane? {
        let lowest = vertices.map { $0.z }.min()!, highest = vertices.map { $0.z }.max()!
        guard hasDepthPlanes, lowest < highest else { return trianglePlane(vertices[0], vertices[0], vertices[0], lowest: lowest, highest: highest) }
        let first = vertices[0]
        func area(_ index: Int) -> Float {
            abs((vertices[index].x - first.x) * (vertices[index + 1].y - first.y) - (vertices[index + 1].x - first.x) * (vertices[index].y - first.y))
        }
        let largest = (1..<(vertices.count - 1)).max { area($0) < area($1) }!
        let plane = trianglePlane(first, vertices[largest], vertices[largest + 1], lowest: lowest, highest: highest)
        let offset = plane.depth - first.z, tolerance = 2 + (abs(plane.slopeX) + abs(plane.slopeY)) / 4
        let isFlat = vertices.allSatisfy {
            abs(plane.depth + ($0.x - plane.originX) * plane.slopeX + ($0.y - plane.originY) * plane.slopeY - offset - $0.z) <= tolerance
        }
        return isFlat ? plane : nil
    }

    private func fillFlat(_ vertices: [WindowVertex], color: SIMD4<Float>, depth: ExpressGraphicsDepthPlane?,
                          frameBuffer: inout ExpressGraphicsFrameBuffer) {
        guard let depth else {
            for index in 1..<(vertices.count - 1) {
                let triangle = [vertices[0], vertices[index], vertices[index + 1]], z = triangle.map { $0.z }
                fillFlat(triangle, color: color, depth: trianglePlane(triangle[0], triangle[1], triangle[2], lowest: z.min()!, highest: z.max()!),
                         frameBuffer: &frameBuffer)
            }
            return
        }
        if let renderer = frameBuffer.renderer {
            let bounds = Self.bounds(vertices)
            record(.flatPolygon, left: bounds.left, bottom: bounds.bottom, right: bounds.right, top: bounds.top,
                   color: color, stippled: true,
                   data: vertices.flatMap { [$0.x.bitPattern, $0.y.bitPattern] }, parameters: [UInt32(vertices.count)],
                   depth: depth, renderer: renderer)
            return
        }
        guard let rows = Self.coveredRows(vertices) else { return }
        for row in rows {
            let centerY = Float(row) + 0.5
            var left = Float.infinity, right = -Float.infinity
            for index in vertices.indices {
                let (a, b) = Self.upward(vertices[index], vertices[(index + 1) % vertices.count])
                guard a.y != b.y, centerY >= a.y, centerY < b.y else { continue }
                let crossing = a.x + (centerY - a.y) * (b.x - a.x) / (b.y - a.y)
                left = min(left, crossing); right = max(right, crossing)
            }
            guard left < right else { continue }
            drawRun(y: row, fromX: Int((left - 0.5).rounded(.up)), toX: Int((right - 0.5).rounded(.up)),
                    color: color, stippled: true, depth: depth, frameBuffer: &frameBuffer)
        }
    }

    private func fillShaded(_ triangle: [WindowVertex], depth: ExpressGraphicsDepthPlane?,
                            frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let z = triangle.map { $0.z }
        let depth = depth ?? trianglePlane(triangle[0], triangle[1], triangle[2], lowest: z.min()!, highest: z.max()!)
        if let renderer = frameBuffer.renderer {
            let bounds = Self.bounds(triangle)
            record(.shadedTriangle, left: bounds.left, bottom: bounds.bottom, right: bounds.right, top: bounds.top,
                   color: nil, stippled: true,
                   data: triangle.flatMap { [$0.x.bitPattern, $0.y.bitPattern] + Self.words($0.color) }, depth: depth, renderer: renderer)
            return
        }
        guard let rows = Self.coveredRows(triangle) else { return }
        let box = drawableBox
        for row in rows where row >= box.bottom && row < box.top {
            let centerY = Float(row) + 0.5
            var crossings = [WindowVertex]()
            for index in 0..<3 {
                let (a, b) = Self.upward(triangle[index], triangle[(index + 1) % 3])
                guard a.y != b.y, centerY >= a.y, centerY < b.y else { continue }
                let t = (centerY - a.y) / (b.y - a.y)
                crossings.append(WindowVertex(x: a.x + (b.x - a.x) * t, y: centerY, color: a.color + (b.color - a.color) * t))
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
                drawPixel(x: x, y: row, color: left.color + (right.color - left.color) * t, depth: depth, frameBuffer: &frameBuffer)
            }
        }
    }

    /// Two corners; the box between their screen positions, filled or as a
    /// one-pixel outline, in the current colour.
    private mutating func drawScreenBox(words: [ReceivedWord], isFilled: Bool,
                                        frameBuffer: inout ExpressGraphicsFrameBuffer) {
        guard let first = windowVertex(of: transform(words[0].number, words[1].number, 0, 1)),
              let second = windowVertex(of: transform(words[2].number, words[3].number, 0, 1)) else { return }
        let color = first.color, depth = ExpressGraphicsDepthPlane(depth: first.z)
        drawnPrimitiveCount += 1
        defer { frameBuffer.noteChange() }
        if isFilled {
            let left = min(first.x, second.x), right = max(first.x, second.x)
            let bottom = min(first.y, second.y), top = max(first.y, second.y)
            let corners = [(left, bottom), (right, bottom), (right, top), (left, top)]
            trackScreenBox(of: corners.map { WindowVertex(x: $0.0, y: $0.1, color: color) })
            fillFlat(corners.map { WindowVertex(x: $0.0, y: $0.1, color: color) }, color: color, depth: depth, frameBuffer: &frameBuffer)
            return
        }
        let left = Int(min(first.x, second.x).rounded(.down)), right = Int(max(first.x, second.x).rounded(.down))
        let bottom = Int(min(first.y, second.y).rounded(.down)), top = Int(max(first.y, second.y).rounded(.down))
        guard right - left <= 4 * ExpressGraphicsFrameBuffer.width, top - bottom <= 4 * ExpressGraphicsFrameBuffer.height else { return }
        trackScreenBox(left: left, bottom: bottom, right: right + 1, top: top + 1)
        drawRun(y: bottom, fromX: left, toX: right + 1, color: color, depth: depth, frameBuffer: &frameBuffer)
        if top > bottom { drawRun(y: top, fromX: left, toX: right + 1, color: color, depth: depth, frameBuffer: &frameBuffer) }
        guard top - bottom >= 2 else { return }
        if let renderer = frameBuffer.renderer {
            for x in right > left ? [left, right] : [left] {
                record(.box, left: x, bottom: bottom + 1, right: x + 1, top: top, color: color, depth: depth, renderer: renderer)
            }
            return
        }
        for y in (bottom + 1)..<top {
            drawPixel(x: left, y: y, color: color, depth: depth, frameBuffer: &frameBuffer)
            if right > left { drawPixel(x: right, y: y, color: color, depth: depth, frameBuffer: &frameBuffer) }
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
            context.characterPosition = CharacterPosition(position.x + highHalf(words[2]), position.y + lowHalf(words[2]))
        }
        guard let position, width > 0, height > 0, width <= 32 else { return }
        var rows = [UInt32]()
        if entry == 0x06c || entry == 0x06d || entry == 0x06e {
            rows = Array(words[4...])
        } else {
            for word in words[4...] { rows.append((word & 0xffff) << 16); rows.append(word & 0xffff_0000) }
            if words[3] & 1 == 0 { rows.removeFirst() }
        }
        // OpenGL's form (0x06c) takes the raster position's colour.
        drawBitmap(rows: Array(rows.prefix(height)), width: width, left: context.windowOriginX + position.x - highHalf(words[1]),
                   top: context.windowOriginY + position.y - lowHalf(words[1]) + height - 1,
                   color: entry == 0x06c ? context.rasterColor ?? context.drawingColor : context.drawingColor, frameBuffer: &frameBuffer)
    }

    /// 0x18c...0x18e: width and height, then origin and advance as numbers,
    /// a one, and a block of rows from the top one down.
    private mutating func drawRasterBitmap(words: [ReceivedWord], frameBuffer: inout ExpressGraphicsFrameBuffer) {
        let width = Int(words[0].value >> 16), height = Int(words[0].value & 0xffff)
        guard let position = context.characterPosition else { return }
        context.characterPosition = CharacterPosition(position.x + Self.pixel(words[3].number), position.y + Self.pixel(words[4].number))
        guard width > 0, height > 0, width <= 32 else { return }
        drawBitmap(rows: words.dropFirst(6).prefix(height).map { $0.value }, width: width,
                   left: context.windowOriginX + position.x - Self.pixel(words[1].number),
                   top: context.windowOriginY + position.y - Self.pixel(words[2].number) + height - 1,
                   color: context.rasterColor ?? context.drawingColor, frameBuffer: &frameBuffer)
    }

    /// Rows from the top one down, the most significant bit leftmost.
    private mutating func drawBitmap(rows: [UInt32], width: Int, left: Int, top: Int, color: SIMD4<Float>,
                                     frameBuffer: inout ExpressGraphicsFrameBuffer) {
        trackScreenBox(left: left, bottom: top + 1 - rows.count, right: left + width, top: top + 1)
        if let renderer = frameBuffer.renderer {
            record(.bitmap, left: left, bottom: top + 1 - rows.count, right: left + width, top: top + 1, color: color, data: rows,
                   parameters: [Self.word(left), Self.word(top), 1, Self.word(-1)], depth: characterDepth, renderer: renderer)
            frameBuffer.noteChange()
            drawnPrimitiveCount += 1
            return
        }
        for (rowIndex, rowBits) in rows.enumerated() {
            for column in 0..<width where rowBits & (0x8000_0000 >> UInt32(column)) != 0 {
                drawPixel(x: left + column, y: top - rowIndex, color: color, depth: characterDepth, frameBuffer: &frameBuffer)
            }
        }
        frameBuffer.noteChange()
        drawnPrimitiveCount += 1
    }
}

// MARK: Saved states

extension ExpressGraphicsGeometryCommandInterpreter {
    mutating func transferState(_ state: MachineState) {
        state("context", &context)
        state("currentContextIdentifier", &currentContextIdentifier)
        state("parkedContexts", &parkedContexts)
        state("completedCommandCounts", &completedCommandCounts)
        state("abandonedCommandCount", &abandonedCommandCount)
        state("drawnPrimitiveCount", &drawnPrimitiveCount)
        state("pendingCommandIndex", &pendingCommandIndex)
        state("pendingCommandTotalWordCount", &pendingCommandTotalWordCount)
        state("pendingWords", &pendingWords)
        state("portIndex", &portIndex)
        state("portWords", &portWords)
        state("pixelDMAWrite", &pixelDMAWrite)
        state("pixelWordsForDMARead", &pixelWordsForDMARead)
        state("nextPixelWordForDMARead", &nextPixelWordForDMARead)
        state("stagedPixelWords", &stagedPixelWords)
    }
}
