// SerialConsoleWindow.swift — the terminal on the guest's first serial port in
// a window of its own: IRIX's second way in when the graphics screen does not
// answer, and the boot PROM's console on a machine set to `console d`.

import AppKit
import XIRI

/// The terminal, fed by the emulation thread and looked at by the main one.
/// It listens from the start, so the window shows what came before it opened.
final class SerialConsole: @unchecked Sendable {
    static let shared = SerialConsole()
    static let recordName = "console"

    private let lock = NSLock()
    private var terminal = SerialTerminal()
    /// Tells of a new terminal in place of the old.
    private(set) var replacementCount = 0

    /// Returns what the terminal answers.
    func receive(_ byte: UInt8) -> [UInt8] { lock.withLock { terminal.receive(byte); return terminal.takeAnswers() } }

    func look<Result>(_ body: (SerialTerminal) -> Result) -> Result { lock.withLock { body(terminal) } }

    /// The text goes along with a saved machine.
    func save(toFolder folder: String) {
        FileManager.default.createFile(atPath: folder + "/" + Self.recordName, contents: Data(look { $0.record }))
    }

    /// Machines saved before there was a terminal have none.
    func restore(fromFolder folder: String) {
        let saved = SerialTerminal(record: [UInt8](FileManager.default.contents(atPath: folder + "/" + Self.recordName) ?? Data()))
        lock.withLock { terminal = saved; replacementCount += 1 }
    }
}

final class SerialConsoleView: MachineView, NSMenuItemValidation {
    private typealias Place = (line: Int, column: Int)
    private static let margin: CGFloat = 8
    private static let background = NSColor(srgbRed: 0.07, green: 0.05, blue: 0.13, alpha: 1)
    private static let foreground = NSColor(srgbRed: 0.85, green: 0.82, blue: 0.93, alpha: 1)

    private let console: SerialConsole
    private let send: ([UInt8]) -> Void
    private var drawnGeneration = -1, drawnReplacement = -1, knownBellCount = 0
    /// The first line shown while looking back; nil follows the newest text.
    private var pinnedLine: Int?
    private var scrollRemainder: CGFloat = 0
    private var selection: (anchor: Place, end: Place)?

    private var font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), boldFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .bold)
    private var cell = NSSize(width: 8, height: 16)

    init(machine: IndigoMachine, console: SerialConsole, send: @escaping ([UInt8]) -> Void) {
        self.console = console
        self.send = send
        super.init(machine: machine, frame: .zero)
        setFrameSize(Self.size(fontSize: 13))
        fitFont()
        setAccessibilityElement(true)
        setAccessibilityRole(.textArea)
        setAccessibilityLabel("Serial console")
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func accessibilityValue() -> Any? { console.look { $0.text(from: ($0.screenLine, 0), to: ($0.endLine, 0)) } }

    // MARK: Size. The terminal always has 80 x 24 characters; a larger window has larger ones.

    private static func cell(_ font: NSFont) -> NSSize {
        NSSize(width: ("0" as NSString).size(withAttributes: [.font: font]).width, height: ceil(font.ascender - font.descender + font.leading) + 1)
    }

    private static func size(fontSize: CGFloat) -> NSSize {
        let cell = cell(.monospacedSystemFont(ofSize: fontSize, weight: .regular))
        return NSSize(width: ceil(cell.width * CGFloat(SerialTerminal.columnCount) + 2 * margin), height: cell.height * CGFloat(SerialTerminal.lineCount) + 2 * margin)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitFont()
    }

    private func fitFont() {
        var size: CGFloat = 6
        while size < 60, case let next = Self.size(fontSize: size + 0.5), next.width <= bounds.width, next.height <= bounds.height { size += 0.5 }
        font = .monospacedSystemFont(ofSize: size, weight: .regular)
        boldFont = .monospacedSystemFont(ofSize: size, weight: .bold)
        cell = Self.cell(font)
        needsDisplay = true
    }

    private var origin: NSPoint {
        NSPoint(x: ((bounds.width - cell.width * CGFloat(SerialTerminal.columnCount)) / 2).rounded(.down),
                y: ((bounds.height - cell.height * CGFloat(SerialTerminal.lineCount)) / 2).rounded(.down))
    }

    // MARK: Drawing

    func refreshIfChanged() {
        let (generation, bellCount) = console.look { ($0.generation, $0.bellCount) }
        if drawnReplacement != console.replacementCount {
            (drawnReplacement, drawnGeneration, knownBellCount, selection, pinnedLine) = (console.replacementCount, -1, bellCount, nil, nil)
        }
        if bellCount != knownBellCount {
            knownBellCount = bellCount
            if window?.isKeyWindow == true { NSSound.beep() }
        }
        guard generation != drawnGeneration else { return }
        drawnGeneration = generation
        needsDisplay = true
    }

    private func topLine(_ terminal: SerialTerminal) -> Int { min(max(pinnedLine ?? .max, terminal.firstLine), terminal.screenLine) }

    override func draw(_ dirtyRect: NSRect) {
        let terminal = console.look { $0 }
        let paper = terminal.isReversed ? Self.foreground : Self.background, ink = terminal.isReversed ? Self.background : Self.foreground
        paper.setFill()
        bounds.fill()
        let top = topLine(terminal), origin = origin
        let selected = selection.map { $0.anchor < $0.end ? ($0.anchor, $0.end) : ($0.end, $0.anchor) }
        for row in 0..<SerialTerminal.lineCount {
            let number = top + row, cells = terminal.line(number), y = origin.y + CGFloat(row) * cell.height
            var column = 0
            while column < cells.count {
                let style = cells[column].style, isSelected = selected.map { (number, column) >= $0.0 && (number, column) < $0.1 } ?? false
                let start = column
                var characters = String.UnicodeScalarView()
                while column < cells.count, cells[column].style == style,
                      (selected.map { (number, column) >= $0.0 && (number, column) < $0.1 } ?? false) == isSelected {
                    characters.append(cells[column].character)
                    column += 1
                }
                let isReversed = style.contains(.reverse), text = String(characters)
                let box = NSRect(x: origin.x + CGFloat(start) * cell.width, y: y, width: CGFloat(column - start) * cell.width, height: cell.height)
                if isReversed || isSelected { (isSelected ? NSColor.selectedTextBackgroundColor : ink).setFill(); box.fill() }
                guard style.contains(.underline) || text.contains(where: { $0 != " " }) else { continue }
                var attributes: [NSAttributedString.Key: Any] = [.font: style.isDisjoint(with: [.bold, .blink]) ? font : boldFont,
                                                                 .foregroundColor: isSelected ? NSColor.selectedTextColor : isReversed ? paper : ink]
                if style.contains(.underline) { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                (text as NSString).draw(at: box.origin, withAttributes: attributes)
            }
        }
        let cursorRow = terminal.cursorLine - top
        guard terminal.showsCursor, cursorRow < SerialTerminal.lineCount else { return }
        let box = NSRect(x: origin.x + CGFloat(terminal.cursorColumn) * cell.width, y: origin.y + CGFloat(cursorRow) * cell.height, width: cell.width, height: cell.height)
        ink.withAlphaComponent(0.6).set()
        if window?.isKeyWindow == true { box.fill(using: .sourceOver) } else { box.insetBy(dx: 0.5, dy: 0.5).frame() }
    }

    // MARK: Looking back and marking

    private func look(back lines: Int) {
        let (first, screen, top) = console.look { ($0.firstLine, $0.screenLine, topLine($0)) }
        let line = max(first, top - lines)
        pinnedLine = line >= screen ? nil : line
        needsDisplay = true
    }

    override func scrollWheel(with event: NSEvent) {
        scrollRemainder += event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / cell.height : event.scrollingDeltaY
        let lines = Int(scrollRemainder)
        scrollRemainder -= CGFloat(lines)
        if lines != 0 { look(back: lines) }
    }

    /// The nearest gap between two characters.
    private func place(_ event: NSEvent, rounding: FloatingPointRoundingRule = .toNearestOrAwayFromZero) -> Place {
        let point = convert(event.locationInWindow, from: nil)
        let row = min(max(Int(((point.y - origin.y) / cell.height).rounded(.down)), 0), SerialTerminal.lineCount - 1)
        let column = min(max(Int(((point.x - origin.x) / cell.width).rounded(rounding)), 0), SerialTerminal.columnCount)
        return (console.look(topLine) + row, column)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        switch event.clickCount {
        case 1: let start = place(event); selection = (start, start)
        case 2:
            let spot = place(event, rounding: .down), cells = console.look { $0.line(spot.line) }
            guard spot.column < cells.count, cells[spot.column].character != " " else { return }
            let left = cells[..<spot.column].lastIndex { $0.character == " " }.map { $0 + 1 } ?? 0
            let right = cells[spot.column...].firstIndex { $0.character == " " } ?? cells.count
            selection = ((spot.line, left), (spot.line, right))
        default: let line = place(event).line; selection = ((line, 0), (line + 1, 0))
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let selection else { return }
        let y = convert(event.locationInWindow, from: nil).y
        if y < 0 { look(back: 1) } else if y > bounds.height { look(back: -1) }
        self.selection = (selection.anchor, place(event))
        needsDisplay = true
    }

    private var markedText: String {
        guard let selection else { return "" }
        let (start, end) = selection.anchor < selection.end ? (selection.anchor, selection.end) : (selection.end, selection.anchor)
        return console.look { $0.text(from: start, to: end) }
    }

    @objc func copy(_ sender: Any?) {
        let text = markedText
        guard !text.isEmpty else { return }
        ClipboardSharing.pasteboard.clearContents()
        ClipboardSharing.pasteboard.setString(text, forType: .string)
    }

    @objc func paste(_ sender: Any?) {
        guard let text = ClipboardSharing.pasteboard.string(forType: .string) else { return }
        type(GuestClipboard.typeable(text).map { $0 == 0x0a ? 0x0d : $0 })
    }

    @objc override func selectAll(_ sender: Any?) {
        selection = console.look { (($0.firstLine, 0), ($0.endLine, 0)) }
        needsDisplay = true
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)): return !markedText.isEmpty
        case #selector(paste(_:)): return ClipboardSharing.pasteboard.availableType(from: [.string]) != nil
        default: return true
        }
    }

    // MARK: Keys, as a VT100 sends them

    private func type(_ bytes: [UInt8]) {
        pinnedLine = nil
        selection = nil
        needsDisplay = true
        send(bytes)
    }

    override func keyDown(with event: NSEvent) {
        let arrows: [UInt16: String] = [126: "A", 125: "B", 124: "C", 123: "D"], functionKeys: [UInt16: String] = [122: "P", 120: "Q", 99: "R", 118: "S"]
        switch event.keyCode {
        case 116: look(back: SerialTerminal.lineCount - 1)
        case 121: look(back: 1 - SerialTerminal.lineCount)
        case 115: look(back: SerialTerminal.lineCount * 1000)
        case 119: look(back: -SerialTerminal.lineCount * 1000)
        // Its backspace key; what the Mac sends for it is DEL.
        case 51: type([0x08])
        case 117: type([0x7f])
        case 36, 76: type([0x0d])
        default:
            if let key = arrows[event.keyCode] { type(Array(((console.look(\.usesApplicationCursorKeys) ? "\u{1b}O" : "\u{1b}[") + key).utf8)) }
            else if let key = functionKeys[event.keyCode] { type(Array(("\u{1b}O" + key).utf8)) }
            else if let characters = event.characters, !characters.isEmpty,
                    characters.unicodeScalars.allSatisfy({ !(0xf700...0xf8ff).contains($0.value) }) {
                let bytes = characters.unicodeScalars.allSatisfy { $0.value < 32 } ? characters.utf8.map { $0 } : GuestClipboard.typeable(characters)
                if !bytes.isEmpty { type(bytes) }
            }
        }
    }
}

final class SerialConsoleWindow {
    let window: NSWindow
    private let view: SerialConsoleView
    private var timer: Timer?

    init(machine: IndigoMachine, title: String) {
        view = SerialConsoleView(machine: machine, console: .shared) { machine.consoleSerialChannel.enqueueHostInput($0) }
        window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = title
        window.contentView = view
        window.contentAspectRatio = view.frame.size
        window.contentMinSize = NSSize(width: view.frame.width / 2, height: view.frame.height / 2)
        window.center()
        window.setFrameAutosaveName("SerialConsole")
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [view] _ in view.needsDisplay = true }
        }
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self, window.isVisible else { return }
            view.refreshIfChanged()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func writePicture(to path: String) {
        guard let picture = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: picture)
        try? picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(view)
    }
}
