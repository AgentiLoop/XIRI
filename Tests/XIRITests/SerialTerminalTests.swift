import XCTest
@testable import XIRI

final class SerialTerminalTests: XCTestCase {
    private var terminal = SerialTerminal()

    override func setUp() { terminal = SerialTerminal() }

    private func send(_ text: String) { for byte in text.unicodeScalars { terminal.receive(UInt8(byte.value)) } }
    private func line(_ number: Int) -> String {
        terminal.text(from: (terminal.screenLine + number, 0), to: (terminal.screenLine + number, 80))
    }
    private var cursor: [Int] { [terminal.cursorLine - terminal.screenLine, terminal.cursorColumn] }
    private func style(_ line: Int, _ column: Int) -> SerialTerminal.Style { terminal.line(terminal.screenLine + line)[column].style }

    func testTextScrollsIntoTheHistory() {
        for number in 0..<30 { send("line \(number)\r\n") }
        XCTAssertEqual(line(0), "line 7")
        XCTAssertEqual(cursor, [23, 0])
        XCTAssertEqual(terminal.text(from: (terminal.firstLine, 5), to: (1, 6)), "0\nline 1")
        XCTAssertEqual(terminal.screenLine, 7)
    }

    func testHistoryIsBoundedAndLinesKeepTheirNumbers() {
        for number in 0..<13_000 { send("\(number)\r\n") }
        XCTAssertGreaterThan(terminal.firstLine, 0)
        XCTAssertLessThanOrEqual(terminal.screenLine - terminal.firstLine, SerialTerminal.historyLimit + 1000)
        XCTAssertEqual(terminal.text(from: (12_000, 0), to: (12_000, 80)), "12000")
        XCTAssertEqual(terminal.text(from: (0, 0), to: (0, 80)), "")
    }

    /// terminfo's xenl: 80 characters do not yet move to the next line.
    func testLastColumnWrapsOnlyWithTheNextCharacter() {
        send(String(repeating: "x", count: 80))
        XCTAssertEqual(cursor, [0, 79])
        send("\r\ny")
        XCTAssertEqual(line(1), "y")
        send("\u{1b}[1;80Hab")
        XCTAssertEqual(line(1), "b")
        send("\u{1b}[?7l\u{1b}[3;80Hcd")
        XCTAssertEqual([line(2).last, line(3).last], ["d", nil])
    }

    func testBackspaceTabsAndControlsInsideASequence() {
        send("ab\u{8} \u{8}c\tz\u{1b}[2\r;5Hq")
        XCTAssertEqual(line(0), "ac      z")
        XCTAssertEqual(line(1), "    q")
        send("\u{1b}[3g\r\t")
        XCTAssertEqual(cursor, [1, 79])
    }

    func testScrollingRegionLeavesTheRestAlone() {
        for number in 0..<24 { send("\u{1b}[\(number + 1)H\(number)") }
        send("\u{1b}[3;5r")
        XCTAssertEqual(cursor, [0, 0])
        send("\u{1b}[5H\nnew")
        XCTAssertEqual((1...5).map(line), ["1", "3", "4", "new", "5"])
        XCTAssertEqual(terminal.screenLine, 0, "nothing for the history")
        send("\u{1b}[3H\u{1b}M")
        XCTAssertEqual((1...5).map(line), ["1", "", "3", "4", "5"])
        send("\u{1b}[?6h\u{1b}[2;1Ho\u{1b}[99Hu")
        XCTAssertEqual((2...5).map(line), ["", "o", "u", "5"])
        send("\u{1b}[6n")
        XCTAssertEqual(String(decoding: terminal.takeAnswers(), as: UTF8.self), "\u{1b}[3;2R")
    }

    func testErasing() {
        for number in 0..<24 { send("\u{1b}[\(number + 1)Habcdef") }
        send("\u{1b}[2;3H\u{1b}[K\u{1b}[3;3H\u{1b}[1K\u{1b}[23;2H\u{1b}[J")
        XCTAssertEqual([line(1), line(2), line(22), line(23)], ["ab", "   def", "a", ""])
        XCTAssertEqual(cursor, [22, 1])
        send("\u{1b}[5;3H\u{1b}[1J")
        XCTAssertEqual([line(3), line(4), line(5)], ["", "   def", "abcdef"])
        // The screen that `clear` takes away stays in the history.
        send("\u{1b}[H\u{1b}[J")
        XCTAssertEqual(line(5), "")
        XCTAssertEqual(terminal.text(from: (5, 0), to: (5, 80)), "abcdef")
    }

    func testStylesSaveAndRestore() {
        send("\u{1b}[1;7mA\u{1b}7\u{1b}[mB\u{1b}[0;4;5mC\u{1b}8D")
        XCTAssertEqual(line(0), "ADC")
        XCTAssertEqual([style(0, 0), style(0, 1), style(0, 2)], [[.bold, .reverse], [.bold, .reverse], [.underline, .blink]])
    }

    func testLineDrawingSet() {
        send("\u{1b}(B\u{1b})0lq\u{e}lqk\u{f}x")
        XCTAssertEqual(line(0), "lq┌─┐x")
    }

    func testInsertionAndDeletion() {
        send("abcdef\u{1b}[1;3H\u{1b}[2P\u{1b}[@X\u{1b}[4h12\u{1b}[4l")
        XCTAssertEqual(line(0), "abX12ef")
        send("\r\nsecond\u{1b}[1H\u{1b}[L")
        XCTAssertEqual([line(0), line(1), line(2)], ["", "abX12ef", "second"])
        send("\u{1b}[2M")
        XCTAssertEqual(line(0), "second")
    }

    func testUnknownSequencesLeaveNothingBehind() {
        send("a\u{1b}[?1049h\u{1b}[>c\u{1b}[38;5;1mb\u{1b}]0;title\u{7}c\u{1b}Pq\u{1b}\\d\u{1b}[12\u{18}e\u{1b}=\u{1b}[!pf")
        XCTAssertEqual(line(0), "abcdef")
        XCTAssertEqual(terminal.bellCount, 0)
        send("\u{7}")
        XCTAssertEqual(terminal.bellCount, 1)
    }

    func testAnswersAndKeysMode() {
        send("\u{1b}[c\u{1b}[5n\u{1b}[?1h")
        XCTAssertEqual(String(decoding: terminal.takeAnswers(), as: UTF8.self), "\u{1b}[?1;2c\u{1b}[0n")
        XCTAssertEqual(terminal.takeAnswers(), [])
        XCTAssertTrue(terminal.usesApplicationCursorKeys)
        send("\u{1b}c")
        XCTAssertFalse(terminal.usesApplicationCursorKeys)
    }

    func testRecordMakesTheSameTerminalAgain() {
        for number in 0..<40 { send("\u{1b}[7m\(number)\u{1b}[m\r\n\u{1b}[c") }
        send("\u{1b}[5;20r\u{1b}[7;9Hhere")
        var copy = SerialTerminal(record: terminal.record)
        XCTAssertEqual(copy.endLine, terminal.endLine)
        XCTAssertEqual((0..<copy.endLine).map(copy.line), (0..<terminal.endLine).map(terminal.line))
        XCTAssertEqual([copy.cursorLine, copy.cursorColumn], [terminal.cursorLine, terminal.cursorColumn])
        XCTAssertEqual(copy.takeAnswers(), [])
    }

    /// Whatever comes, nothing may be out of bounds.
    func testAnyBytesAreTaken() {
        var state: UInt64 = 7
        let likely = Array("\u{1b}[;?0123456789ABCDHJKLMPX@rhlmgdGf78DEM()#c\n\r\t\u{8}".utf8)
        for _ in 0..<400_000 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let value = state >> 33
            terminal.receive(value & 3 == 0 ? UInt8(truncatingIfNeeded: value >> 8) : likely[Int(value >> 8) % likely.count])
        }
        XCTAssertTrue((0..<80).contains(terminal.cursorColumn))
        XCTAssertTrue((terminal.screenLine..<terminal.endLine).contains(terminal.cursorLine))
        XCTAssertTrue((terminal.firstLine..<terminal.endLine).allSatisfy { terminal.line($0).count == 80 })
        XCTAssertLessThanOrEqual(terminal.record.count, SerialTerminal.recordLimit * 2)
    }
}
