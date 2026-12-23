// SerialTerminal.swift — a VT100 for the guest's serial console, which IRIX
// takes the terminal on its first port to be (/etc/ttytype). Always 80 columns
// and 24 lines, like the real one, with a history of the lines that have gone.
// After DEC's VT100 User Guide (EK-VT100-UG), chapter 3; from its successors
// the hidden cursor and the insertion and deletion of characters and lines.

import Foundation

public struct SerialTerminal {
    public struct Style: OptionSet {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let bold = Style(rawValue: 1), underline = Style(rawValue: 2), blink = Style(rawValue: 4), reverse = Style(rawValue: 8)
    }
    public struct Cell: Equatable {
        public var character: Unicode.Scalar = " "
        public var style: Style = []
    }

    public static let columnCount = 80, lineCount = 24
    static let historyLimit = 10_000, recordLimit = 1 << 20
    private static let blankLine = [Cell](repeating: Cell(), count: columnCount)

    private var screen = [[Cell]](repeating: blankLine, count: lineCount)
    private var history = [[Cell]]()
    /// Lines have numbers that stay: how many the history has let go.
    private var forgottenLineCount = 0

    private struct Cursor {
        var line = 0, column = 0, style: Style = []
        /// A character in the last column leaves the cursor there; only the next one wraps.
        var wrapsNext = false
        var usesOrigin = false
        var characterSets = [false, false], characterSet = 0   // Whether G0 and G1 hold the line drawing set.
    }
    private var cursor = Cursor(), savedCursor = Cursor()
    private var region = 0..<lineCount
    private var tabStops = Set(stride(from: 8, to: columnCount, by: 8))
    private var wraps = true, inserts = false
    public private(set) var showsCursor = true, isReversed = false, usesApplicationCursorKeys = false
    /// Counts the bells, and every change to what can be seen.
    public private(set) var bellCount = 0, generation = 0

    private enum Parser { case text, escape, designation(Int), alignment, ignoredByte, control, string, stringEscape }
    private var parser = Parser.text
    private var parameters = [Int](), isPrivate = false, isUnknown = false

    /// The bytes as they came: a saved machine keeps these.
    public private(set) var record = [UInt8]()
    /// Answers to the guest's questions about the terminal.
    private var answers = [UInt8]()

    public init() {}

    // MARK: Looking

    public var firstLine: Int { forgottenLineCount }
    /// The number of the uppermost line on the screen.
    public var screenLine: Int { forgottenLineCount + history.count }
    public var endLine: Int { screenLine + Self.lineCount }
    public var cursorLine: Int { screenLine + cursor.line }
    public var cursorColumn: Int { cursor.column }

    public func line(_ number: Int) -> [Cell] {
        let index = number - forgottenLineCount
        guard index >= 0, index < history.count + Self.lineCount else { return Self.blankLine }
        return index < history.count ? history[index] : screen[index - history.count]
    }

    /// From one place up to, not including, another; blanks at line ends left out.
    public func text(from start: (line: Int, column: Int), to end: (line: Int, column: Int)) -> String {
        let first = max(start.line, firstLine), last = min(end.line, endLine - 1)
        guard start < end, first <= last else { return "" }
        return (first...last).map { number in
            let cells = line(number)
            let left = number == start.line ? min(start.column, cells.count) : 0
            let right = number == end.line ? min(end.column, cells.count) : cells.count
            var characters = cells[left..<max(left, right)].map(\.character)
            while characters.last == " " { characters.removeLast() }
            return String(String.UnicodeScalarView(characters))
        }.joined(separator: "\n")
    }

    public mutating func takeAnswers() -> [UInt8] {
        defer { answers = [] }
        return answers
    }

    // MARK: Receiving

    public mutating func receive(_ byte: UInt8) {
        record.append(byte)
        if record.count > Self.recordLimit * 2 { record.removeFirst(record.count - Self.recordLimit) }
        generation += 1
        switch byte {
        // These work in the middle of a sequence, too.
        case 0x00, 0x7f: return
        case 0x18, 0x1a: parser = .text
        case 0x1b:
            if case .string = parser { parser = .stringEscape } else { parser = .escape }
        case 0x07:
            if case .string = parser { parser = .text } else { bellCount += 1 }
        case 0x01..<0x20:
            if case .string = parser { return }
            controlCharacter(byte)
        default: receivePrintable(byte)
        }
    }

    /// The bytes of a saved machine, without answering them again.
    public init(record: [UInt8]) {
        for byte in record { receive(byte) }
        answers = []
    }

    private mutating func controlCharacter(_ byte: UInt8) {
        switch byte {
        case 0x08: cursor.column = max(0, cursor.column - 1); cursor.wrapsNext = false
        case 0x09:
            cursor.column = tabStops.filter { $0 > cursor.column }.min() ?? Self.columnCount - 1
            cursor.wrapsNext = false
        case 0x0a, 0x0b, 0x0c: lineFeed()
        case 0x0d: cursor.column = 0; cursor.wrapsNext = false
        case 0x0e: cursor.characterSet = 1
        case 0x0f: cursor.characterSet = 0
        default: break
        }
    }

    private mutating func receivePrintable(_ byte: UInt8) {
        switch parser {
        case .text: if byte < 0x80 || byte >= 0xa0 { put(byte) }
        case .escape, .stringEscape: escape(byte)
        case .designation(let set):
            cursor.characterSets[set] = byte == UInt8(ascii: "0") || byte == UInt8(ascii: "2")
            parser = .text
        case .alignment:
            if byte == UInt8(ascii: "8") {
                screen = [[Cell]](repeating: [Cell](repeating: Cell(character: "E"), count: Self.columnCount), count: Self.lineCount)
            }
            parser = .text
        case .ignoredByte: parser = .text
        case .string: break
        case .control:
            switch byte {
            case 0x30...0x39: parameters[parameters.count - 1] = min(9999, parameters[parameters.count - 1] * 10 + Int(byte - 0x30))
            case 0x3b: if parameters.count < 16 { parameters.append(0) }
            case 0x3f where parameters == [0]: isPrivate = true
            case 0x20...0x3f: isUnknown = true
            default:
                parser = .text
                if byte >= 0x40, byte < 0x7f, !isUnknown { control(byte) }
            }
        }
    }

    // MARK: Characters

    /// 0x60...0x7e of the line drawing set.
    private static let lineDrawing = Array("◆▒␉␌␍␊°±␤␋┘┐┌└┼⎺⎻─⎼⎽├┤┴┬│≤≥π≠£·".unicodeScalars)

    private mutating func put(_ byte: UInt8) {
        if cursor.wrapsNext, wraps { cursor.column = 0; lineFeed() }
        cursor.wrapsNext = false
        let drawsLines = cursor.characterSets[cursor.characterSet] && (0x60...0x7e).contains(byte)
        let cell = Cell(character: drawsLines ? Self.lineDrawing[Int(byte) - 0x60] : Unicode.Scalar(byte), style: cursor.style)
        if inserts { screen[cursor.line].insert(cell, at: cursor.column); screen[cursor.line].removeLast() }
        else { screen[cursor.line][cursor.column] = cell }
        if cursor.column == Self.columnCount - 1 { cursor.wrapsNext = true } else { cursor.column += 1 }
    }

    private mutating func lineFeed() {
        cursor.wrapsNext = false
        if cursor.line == region.upperBound - 1 { scrollUp(1, from: region.lowerBound) }
        else if cursor.line < Self.lineCount - 1 { cursor.line += 1 }
    }

    /// Lines that leave at the top of the whole screen go to the history.
    private mutating func scrollUp(_ count: Int, from top: Int, keeps: Bool = true) {
        for _ in 0..<min(count, region.upperBound - top) {
            let line = screen.remove(at: top)
            screen.insert(Self.blankLine, at: region.upperBound - 1)
            if top == 0, keeps { remember(line) }
        }
    }

    private mutating func remember(_ line: [Cell]) {
        history.append(line)
        // Now and then many at once: each time moves the rest.
        if history.count > Self.historyLimit + 1000 { history.removeFirst(1000); forgottenLineCount += 1000 }
    }

    private mutating func scrollDown(_ count: Int, from top: Int) {
        for _ in 0..<min(count, region.upperBound - top) {
            screen.remove(at: region.upperBound - 1)
            screen.insert(Self.blankLine, at: top)
        }
    }

    // MARK: Sequences

    private mutating func escape(_ byte: UInt8) {
        parser = .text
        switch Character(Unicode.Scalar(byte)) {
        case "[": (parser, parameters, isPrivate, isUnknown) = (.control, [0], false, false)
        case "(": parser = .designation(0)
        case ")": parser = .designation(1)
        case "#": parser = .alignment
        case "*", "+", " ", "%": parser = .ignoredByte
        case "]", "P", "_", "^", "X": parser = .string
        case "7": savedCursor = cursor
        case "8": cursor = savedCursor
        case "D": lineFeed()
        case "E": cursor.column = 0; lineFeed()
        case "M":
            cursor.wrapsNext = false
            if cursor.line == region.lowerBound { scrollDown(1, from: region.lowerBound) } else { cursor.line = max(0, cursor.line - 1) }
        case "H": tabStops.insert(cursor.column)
        case "Z": answers += Array("\u{1b}[?1;2c".utf8)
        case "c": reset()
        default: break
        }
    }

    private mutating func reset() {
        for line in screen where line != Self.blankLine { remember(line) }
        let fresh = SerialTerminal()
        (screen, cursor, savedCursor, region, tabStops) = (fresh.screen, fresh.cursor, fresh.savedCursor, fresh.region, fresh.tabStops)
        (wraps, inserts, showsCursor, isReversed, usesApplicationCursorKeys) = (true, false, true, false, false)
    }

    private mutating func move(line: Int, column: Int) {
        let limits = cursor.usesOrigin ? region : 0..<Self.lineCount
        cursor.line = min(max(line + limits.lowerBound, limits.lowerBound), limits.upperBound - 1)
        cursor.column = min(max(column, 0), Self.columnCount - 1)
        cursor.wrapsNext = false
    }

    private mutating func erase(line: Int, _ columns: Range<Int>) {
        for column in columns { screen[line][column] = Cell() }
    }

    private mutating func control(_ byte: UInt8) {
        let first = parameters[0], count = max(1, first)
        guard !isPrivate || "hlJK".utf8.contains(byte) else { return }
        switch Character(Unicode.Scalar(byte)) {
        // Up and down stop at the edge of the scrolling region if they start inside.
        case "A": cursor.line = max(cursor.line >= region.lowerBound ? region.lowerBound : 0, cursor.line - count); cursor.wrapsNext = false
        case "B", "e":
            cursor.line = min(cursor.line < region.upperBound ? region.upperBound - 1 : Self.lineCount - 1, cursor.line + count)
            cursor.wrapsNext = false
        case "C", "a": cursor.column = min(Self.columnCount - 1, cursor.column + count); cursor.wrapsNext = false
        case "D": cursor.column = max(0, cursor.column - count); cursor.wrapsNext = false
        case "G", "`": cursor.column = min(count, Self.columnCount) - 1; cursor.wrapsNext = false
        case "d": move(line: count - 1, column: cursor.column)
        case "H", "f": move(line: count - 1, column: (parameters.count > 1 ? max(1, parameters[1]) : 1) - 1)
        case "J":
            cursor.wrapsNext = false
            switch first {
            case 0:
                // `clear` erases like this from the top: keep what was there.
                if cursor.line == 0, cursor.column == 0 { rememberScreen() }
                erase(line: cursor.line, cursor.column..<Self.columnCount)
                for line in (cursor.line + 1)..<max(cursor.line + 1, Self.lineCount) { erase(line: line, 0..<Self.columnCount) }
            case 1:
                for line in 0..<cursor.line { erase(line: line, 0..<Self.columnCount) }
                erase(line: cursor.line, 0..<cursor.column + 1)
            case 2:
                rememberScreen()
                for line in 0..<Self.lineCount { erase(line: line, 0..<Self.columnCount) }
            default: break
            }
        case "K":
            cursor.wrapsNext = false
            switch first {
            case 0: erase(line: cursor.line, cursor.column..<Self.columnCount)
            case 1: erase(line: cursor.line, 0..<cursor.column + 1)
            case 2: erase(line: cursor.line, 0..<Self.columnCount)
            default: break
            }
        case "L" where region.contains(cursor.line): scrollDown(count, from: cursor.line)
        case "M" where region.contains(cursor.line): scrollUp(count, from: cursor.line, keeps: false)
        case "@":
            let amount = min(count, Self.columnCount - cursor.column)
            screen[cursor.line].insert(contentsOf: [Cell](repeating: Cell(), count: amount), at: cursor.column)
            screen[cursor.line].removeLast(amount)
        case "P":
            let amount = min(count, Self.columnCount - cursor.column)
            screen[cursor.line].removeSubrange(cursor.column..<cursor.column + amount)
            screen[cursor.line] += [Cell](repeating: Cell(), count: amount)
        case "X": erase(line: cursor.line, cursor.column..<min(Self.columnCount, cursor.column + count))
        case "g":
            if first == 0 { tabStops.remove(cursor.column) } else if first == 3 { tabStops = [] }
        case "m": for parameter in parameters { setStyle(parameter) }
        case "r":
            let top = count - 1, bottom = parameters.count > 1 && parameters[1] > 0 ? min(parameters[1], Self.lineCount) : Self.lineCount
            guard top + 1 < bottom else { return }
            region = top..<bottom
            move(line: 0, column: 0)
        case "h", "l": for parameter in parameters { setMode(parameter, byte == UInt8(ascii: "h")) }
        case "c" where first == 0: answers += Array("\u{1b}[?1;2c".utf8)
        case "n":
            if first == 5 { answers += Array("\u{1b}[0n".utf8) }
            if first == 6 {
                answers += Array("\u{1b}[\(cursor.line - (cursor.usesOrigin ? region.lowerBound : 0) + 1);\(cursor.column + 1)R".utf8)
            }
        default: break
        }
    }

    /// Before the whole screen is erased, up to the last line with anything on it.
    private mutating func rememberScreen() {
        guard let last = screen.lastIndex(where: { $0 != Self.blankLine }) else { return }
        for line in screen[...last] { remember(line) }
    }

    private mutating func setStyle(_ parameter: Int) {
        switch parameter {
        case 0: cursor.style = []
        case 1: cursor.style.insert(.bold)
        case 4: cursor.style.insert(.underline)
        case 5: cursor.style.insert(.blink)
        case 7: cursor.style.insert(.reverse)
        case 22: cursor.style.remove(.bold)
        case 24: cursor.style.remove(.underline)
        case 25: cursor.style.remove(.blink)
        case 27: cursor.style.remove(.reverse)
        default: break
        }
    }

    private mutating func setMode(_ parameter: Int, _ isSet: Bool) {
        switch (isPrivate, parameter) {
        case (false, 4): inserts = isSet
        case (true, 1): usesApplicationCursorKeys = isSet
        case (true, 5): isReversed = isSet
        case (true, 6): cursor.usesOrigin = isSet; move(line: 0, column: 0)
        case (true, 7): wraps = isSet
        case (true, 25): showsCursor = isSet
        default: break
        }
    }
}
