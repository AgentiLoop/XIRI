// PrintOutput.swift — what becomes of the documents the guest prints: files in
// a folder or paper from one of the Mac's printers. PostScript becomes PDF
// with Ghostscript if that is installed; macOS can no longer read it.

import AppKit
import XIRI

final class PrintOutput {
    enum Destination: Equatable {
        case folder(String)
        /// nil: the Mac's default printer.
        case queue(String?)

        /// "mac", "mac:<queue>" or a folder.
        init(_ text: String) {
            if text == "mac" { self = .queue(nil) }
            else if text.hasPrefix("mac:") { self = .queue(String(text.dropFirst(4))) }
            else { self = .folder(URL(fileURLWithPath: (text as NSString).expandingTildeInPath).standardizedFileURL.path) }
        }
    }

    static let standardFolder = "~/Documents/Indigo Prints"
    private static let converters = ["/opt/homebrew/bin/gs", "/usr/local/bin/gs", "/opt/local/bin/gs"]

    private let lock = NSLock()
    private var currentDestination: Destination
    /// Also where the paper queue's files are made.
    private let worker = DispatchQueue(label: "xiri.printing")
    private let report: (String) -> Void
    private let converter: String?
    private let printCommand: String

    init(_ destination: Destination, converter: String? = PrintOutput.converters.first { FileManager.default.isExecutableFile(atPath: $0) },
         printCommand: String = "/usr/bin/lp", report: @escaping (String) -> Void) {
        currentDestination = destination
        self.converter = converter
        self.printCommand = printCommand
        self.report = report
    }

    var destination: Destination {
        get { lock.withLock { currentDestination } }
        set { lock.withLock { currentDestination = newValue } }
    }

    /// From any thread; returns at once.
    func print(_ document: [UInt8]) {
        let destination = destination, date = Date()
        worker.async { [self] in
            do { try finish(Data(document), destination, date) } catch { report("printing: \(error.localizedDescription)") }
        }
    }

    /// Waits until everything has been printed.
    func waitUntilDone() { worker.sync {} }

    // MARK: Files

    private func finish(_ document: Data, _ destination: Destination, _ date: Date) throws {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("xiri-print-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let file = try makeFile(document, in: work)
        switch destination {
        case .folder(let folder):
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
            let name = [formatter.string(from: date), Self.title(of: document)].compactMap { $0 }.joined(separator: " ")
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            var target = URL(fileURLWithPath: folder).appendingPathComponent(name).appendingPathExtension(file.pathExtension), number = 1
            while FileManager.default.fileExists(atPath: target.path) {
                number += 1
                target = URL(fileURLWithPath: folder).appendingPathComponent("\(name) \(number)").appendingPathExtension(file.pathExtension)
            }
            try FileManager.default.moveItem(at: file, to: target)
            report("printed to \(target.path)")
        case .queue(let queue):
            guard file.pathExtension == "pdf" else {
                report("the Mac's printers cannot print this document; it goes to a folder")
                return try finish(document, .init(Self.standardFolder), date)
            }
            let arguments = (queue.map { ["-d", $0] } ?? []) + ["-t", Self.title(of: document) ?? "Indigo", "--", file.path]
            guard Self.run(printCommand, arguments) else {
                report("the Mac's printer did not take this document; it goes to a folder")
                return try finish(document, .init(Self.standardFolder), date)
            }
            report("sent to \(queue.map { "the printer \($0)" } ?? "the Mac's default printer")")
        }
    }

    /// A PDF, or if that cannot be the document as it came.
    private func makeFile(_ document: Data, in folder: URL) throws -> URL {
        let result = folder.appendingPathComponent("print.pdf")
        if IndigoPrinter.isPostScript([UInt8](document.prefix(2))) {
            let source = folder.appendingPathComponent("print.ps")
            try document.write(to: source)
            guard let converter else {
                report("this print stays PostScript: Ghostscript, which makes PDF of it, is not installed (brew install ghostscript)")
                return source
            }
            // The document is the guest's: no access to other files.
            let arguments = ["-q", "-dSAFER", "-dBATCH", "-dNOPAUSE", "-sDEVICE=pdfwrite", "-sOutputFile=\(result.path)", source.path]
            if Self.run(converter, arguments), Self.pageCount(result) > 0 { return result }
            report("Ghostscript could not read this print; it stays PostScript")
            return source
        }
        if Self.isText(document), Self.makeTextPages(String(data: document, encoding: .isoLatin1) ?? "", result) { return result }
        let raw = folder.appendingPathComponent("print.prn")
        try document.write(to: raw)
        return raw
    }

    static func pageCount(_ file: URL) -> Int { CGPDFDocument(file as CFURL)?.numberOfPages ?? 0 }

    private static func run(_ program: String, _ arguments: [String]) -> Bool {
        let process = Process(), ended = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in ended.signal() }
        guard (try? process.run()) != nil else { return false }
        // PostScript is a programming language: some programs never end.
        if ended.wait(timeout: .now() + 180) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            ended.wait()
        }
        return process.terminationReason == .exit && process.terminationStatus == 0
    }

    /// What the document calls itself, fit for a file name. IRIX's lp puts a
    /// banner page in front, whose title starts with its spooling folder.
    static func title(of document: Data) -> String? {
        for line in document.split(whereSeparator: { $0 == 10 || $0 == 13 }) where line.starts(with: Array("%%Title:".utf8)) {
            var text = (String(data: line.dropFirst(8), encoding: .isoLatin1) ?? "").trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("("), text.hasSuffix(")") { text = String(text.dropFirst().dropLast()) }
            if text.contains("/var/tmp/b") { continue }
            // lptops gives its command line: the file's name is enough, unless
            // it is the one in the spooling folder (d0-12).
            if text.hasPrefix("/"), let file = text.split(separator: "/").last { text = String(file) }
            if text.range(of: "^d[0-9]+-[0-9]+$", options: .regularExpression) != nil { return nil }
            text = String(text.map { $0 == "/" || $0 == ":" || $0.unicodeScalars.contains { $0.value < 32 || $0.value == 127 } ? "-" : $0 }.prefix(80))
                .trimmingCharacters(in: CharacterSet(charactersIn: " .-"))
            if !text.isEmpty, text != "atend" { return text }
        }
        return nil
    }

    // MARK: Text

    private static func isText(_ document: Data) -> Bool {
        document.allSatisfy { $0 >= 0x20 && $0 != 0x7f || (0x08...0x0d).contains($0) }
    }

    /// 66 lines of 80 characters a page, as a line printer has them; wider
    /// lines go on in the next one.
    static func makeTextPages(_ text: String, _ file: URL) -> Bool {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(file as CFURL, mediaBox: &box, nil) else { return false }
        let font = CTFontCreateWithName("Courier" as CFString, 11, nil), columns = 80, lineCount = 66
        var advance = CGSize.zero, glyph = CTFontGetGlyphWithName(font, "space" as CFString)
        CTFontGetAdvancesForGlyphs(font, .horizontal, &glyph, &advance, 1)
        /// Characters with their places; two at one place are printed over each other.
        var page = [(line: Int, column: Int, character: Character)](), line = 0, column = 0, pages = 0
        func endPage() {
            context.beginPDFPage(nil)
            for item in page {
                let drawn = CTLineCreateWithAttributedString(NSAttributedString(string: String(item.character), attributes: [.init(kCTFontAttributeName as String): font]))
                context.textPosition = CGPoint(x: (612 - Double(columns) * advance.width) / 2 + Double(item.column) * advance.width, y: 792 - 36 - Double(item.line + 1) * 11)
                CTLineDraw(drawn, context)
            }
            context.endPDFPage()
            (page, line, pages) = ([], 0, pages + 1)
        }
        func endLine() { line += 1; if line == lineCount { endPage() } }
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x08: column = max(0, column - 1)
            case 0x09: column = (column / 8 + 1) * 8
            case 0x0a, 0x0b: endLine(); column = 0
            case 0x0c: endPage(); column = 0
            case 0x0d: column = 0
            default:
                if column >= columns { endLine(); column = 0 }
                if scalar != " " { page.append((line, column, Character(scalar))) }
                column += 1
            }
        }
        if !page.isEmpty || pages == 0 { endPage() }
        context.closePDF()
        return true
    }
}
