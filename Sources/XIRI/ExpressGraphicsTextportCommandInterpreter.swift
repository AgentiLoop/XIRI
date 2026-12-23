// ExpressGraphicsTextportCommandInterpreter.swift
// The drawing commands the boot PROM's text console sends through the GR2
// command FIFO. On the board the FIFO word index selects an entry point of
// the downloaded HQ2 microcode; that microcode is not executed here. Each
// command is carried out directly on the frame buffer instead.
// Command numbers: NetBSD grtworeg.h revision 1.2 (GR2_FIFO_INIT..GR2_FIFO_DATA).
// Argument lists, coordinate conventions and the character format:
// techomancer/gr2 GR2.h ("Textport command formats") and techomancer/iris
// iris-gr2 (both BSD-3-Clause), and NetBSD grtwo.c. Facts only, no code copied.
// Not validated on Indigo hardware. Finish (403) and line (407) are never
// sent by a text console and their arguments are not documented, so they stay
// unsupported, as does every other FIFO word index.

struct ExpressGraphicsTextportCommandInterpreter: Codable {
    enum Command: UInt32, Codable {
        case initialize = 401
        case setColorIndex = 402
        case drawPoint = 404
        case fillRectangle = 405
        case moveCharacterPosition = 406
        case drawCharacter = 408
        case copyRectangle = 409

        /// The command word and the data words that follow it.
        var totalWordCount: Int {
            switch self {
            case .initialize, .setColorIndex: return 1
            case .drawPoint, .moveCharacterPosition: return 2
            case .fillRectangle: return 4
            case .copyRectangle: return 8
            case .drawCharacter: return 25
            }
        }
    }

    /// Every argument after the first arrives at a data word. NetBSD and the
    /// later PROMs the references describe use word 479; the IP20 -005 PROM
    /// sends its arguments to word 0 (stores at 0xbfc32b58...0xbfc32b78).
    static let dataWordIndices: Set<UInt32> = [0, 479]
    static let largestCharacterWidth = 32
    static let largestCharacterHeight = 18

    /// A text console pixel is a colour index in the low eight pixel planes.
    private(set) var currentColorIndex: UInt8 = 0
    /// Where the next character goes; y counts up from the bottom scanline.
    private(set) var characterPositionX = 0
    private(set) var characterPositionY = 0
    /// 0, 1 or 2 by board revision; kept, not interpreted.
    private(set) var initializationArgument: Int32?
    private(set) var completedCommandCounts = [Command: Int]()
    private var commandBeingReceived: Command?
    private var receivedArguments = [Int32]()

    var isWaitingForArguments: Bool { commandBeingReceived != nil }

    /// False when the word is not part of a documented command sequence or
    /// completes a command with arguments outside the documented limits.
    /// A rejected word draws nothing.
    mutating func receive(fifoWordIndex: UInt32, value: UInt32,
                          frameBuffer: inout ExpressGraphicsFrameBuffer) -> Bool {
        if Self.dataWordIndices.contains(fifoWordIndex) {
            guard commandBeingReceived != nil else { return false }
        } else {
            guard commandBeingReceived == nil, let command = Command(rawValue: fifoWordIndex) else { return false }
            commandBeingReceived = command
        }
        receivedArguments.append(Int32(bitPattern: value))
        guard let command = commandBeingReceived, receivedArguments.count == command.totalWordCount else {
            return true
        }
        let arguments = receivedArguments
        commandBeingReceived = nil
        receivedArguments.removeAll(keepingCapacity: true)
        guard execute(command, arguments: arguments.map { Int($0) }, frameBuffer: &frameBuffer) else { return false }
        completedCommandCounts[command, default: 0] += 1
        return true
    }

    private mutating func execute(_ command: Command, arguments: [Int],
                                  frameBuffer: inout ExpressGraphicsFrameBuffer) -> Bool {
        let color = UInt32(currentColorIndex)
        switch command {
        case .initialize:
            initializationArgument = Int32(arguments[0])
            currentColorIndex = 0
            characterPositionX = 0
            characterPositionY = 0
        case .setColorIndex:
            currentColorIndex = UInt8(arguments[0] & 0xff)
        case .drawPoint:
            frameBuffer.fillPixelPlanes(leftX: arguments[0], bottomY: arguments[1],
                                        rightX: arguments[0], topY: arguments[1], value: color)
        case .fillRectangle:
            // Both corners are part of the box.
            frameBuffer.fillPixelPlanes(leftX: min(arguments[0], arguments[2]), bottomY: min(arguments[1], arguments[3]),
                                        rightX: max(arguments[0], arguments[2]), topY: max(arguments[1], arguments[3]),
                                        value: color)
        case .moveCharacterPosition:
            characterPositionX = arguments[0]
            characterPositionY = arguments[1]
        case .drawCharacter:
            return drawCharacter(arguments: arguments, frameBuffer: &frameBuffer)
        case .copyRectangle:
            // Words 0 and 1 size the microcode's staging area and are not
            // needed here. This command alone counts y down from the top
            // scanline and names the top edge of each box.
            let width = arguments[4], height = arguments[5]
            guard width >= 0, height >= 0, width <= ExpressGraphicsFrameBuffer.width,
                  height <= ExpressGraphicsFrameBuffer.height else { return false }
            frameBuffer.copyPixelPlanes(
                sourceLeftX: arguments[2],
                sourceBottomY: ExpressGraphicsFrameBuffer.height - arguments[3] - height,
                width: width, height: height,
                destinationLeftX: arguments[6],
                destinationBottomY: ExpressGraphicsFrameBuffer.height - arguments[7] - height)
        }
        return true
    }

    /// Width, height, row format, origin x and y, advance x and y, then
    /// eighteen rows from the bottom one up. Only set bits are drawn, the
    /// most significant bit leftmost.
    private mutating func drawCharacter(arguments: [Int], frameBuffer: inout ExpressGraphicsFrameBuffer) -> Bool {
        let width = arguments[0], height = arguments[1], rowFormat = arguments[2]
        guard (0...Self.largestCharacterWidth).contains(width), (0...Self.largestCharacterHeight).contains(height),
              rowFormat == 1 || rowFormat == 2 else { return false }
        let leftX = characterPositionX - arguments[3]
        let bottomY = characterPositionY - arguments[4]
        // Format 1 rows are sixteen bits in the low half of the word. Format 2
        // rows are thirty-two bits; NetBSD sends format 2 for its eight-pixel
        // font with the row in the low half, so narrow rows are read there.
        let rowsFillTheWord = rowFormat == 2 && width > 16
        let rows = (0..<height).map { row -> UInt32 in
            let rowWord = UInt32(truncatingIfNeeded: arguments[7 + row])
            return rowsFillTheWord ? rowWord : (rowWord & 0xffff) << 16
        }
        if let renderer = frameBuffer.renderer {
            renderer.draw(.bitmap, left: leftX, bottom: bottomY, right: leftX + width, top: bottomY + height,
                          source: UInt32(currentColorIndex), writeMask: ExpressGraphicsFrameBuffer.pixelPlaneMask,
                          rasterOperation: 3, data: rows,
                          parameters: [UInt32(truncatingIfNeeded: leftX), UInt32(truncatingIfNeeded: bottomY), 1, 1])
            frameBuffer.noteChange()
        } else {
            for row in 0..<height {
                let rowBits = rows[row]
                for column in 0..<width where rowBits & (0x8000_0000 >> UInt32(column)) != 0 {
                    frameBuffer.fillPixelPlanes(leftX: leftX + column, bottomY: bottomY + row,
                                                rightX: leftX + column, topY: bottomY + row,
                                                value: UInt32(currentColorIndex))
                }
            }
        }
        characterPositionX += arguments[5]
        characterPositionY += arguments[6]
        return true
    }
}
