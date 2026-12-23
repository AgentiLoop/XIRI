// RemoteInstallShell.swift
// What IRIX's inst needs of a remote host to install software from it. It
// opens a remote shell (the rcmd protocol, TCP port 514) and types commands:
//
//   ls -inld <path>, /bin/ls -a <path>, dd if=<path> bs=<n> iseek=<n>, echo
//
// each followed by "; ( status=$? ; trap '' 2 ; echo '<mark>' ; echo
// '<mark>'$status 1>&2 )" to find the end of its output. An interrupt sent on
// the error connection ends the command under way.
//
// No shell and no program of the Mac is run for the guest: the few commands
// are carried out here, on the files offered for network booting, read-only.
// Read from IRIX 5.3's libinst.so and the rcmd(3) manual page.

import Foundation

struct RemoteInstallShell {
    let source: NetworkBootSource
    /// False when the command was interrupted or nobody listens any more.
    typealias Output = ([UInt8]) -> Bool

    private static let mark = " ; ( status=$? ; trap '' 2 ; echo '"

    /// One line of the shell's input. Interrupts end `command` alone, so the
    /// marks go to outputs that ignore them.
    func run(line: String, output: Output, errors: Output, markOutput: Output, markErrors: Output) {
        guard let start = line.range(of: Self.mark) else { _ = run(command: line, output: output, errors: errors); return }
        let rest = line[start.upperBound...].components(separatedBy: "'")
        let status = run(command: String(line[..<start.lowerBound]), output: output, errors: errors)
        guard rest.count >= 3 else { return }
        _ = markOutput(Array((rest[0] + "\n").utf8))
        _ = markErrors(Array((rest[2] + "\(status)\n").utf8))
    }

    /// Words, and "|" by itself, with the shell's three kinds of quotes.
    static func words(_ command: String) -> [String] {
        var words = [String](), word = "", isInWord = false, quote: Character?, isEscaped = false
        func end() { if isInWord { words.append(word) }; word = ""; isInWord = false }
        for character in command {
            if isEscaped { word.append(character); isEscaped = false; continue }
            if let open = quote {
                if character == open { quote = nil } else if character == "\\", open == "\"" { isEscaped = true } else { word.append(character) }
                continue
            }
            switch character {
            case "'", "\"": quote = character; isInWord = true
            case "\\": isEscaped = true; isInWord = true
            case " ", "\t", "\n", "\r", "\r\n": end()
            case "|": end(); words.append("|")
            default: word.append(character); isInWord = true
            }
        }
        end()
        return words
    }

    /// Returns the command's status.
    func run(command: String, output: Output, errors: Output) -> Int {
        var input = [UInt8](), status = 0
        let stages = Self.words(command).split(separator: "|", omittingEmptySubsequences: true).map(Array.init)
        for (index, stage) in stages.enumerated() {
            if index == stages.count - 1 { return run(stage, input: input, output: output, errors: errors) }
            var piped = [UInt8]()
            status = run(stage, input: input, output: { piped += $0; return piped.count < 1 << 20 }, errors: errors)
            input = piped
        }
        return status
    }

    private func run(_ words: [String], input: [UInt8], output: Output, errors: Output) -> Int {
        func complain(_ text: String, _ status: Int) -> Int { _ = errors(Array((text + "\n").utf8)); return status }
        let arguments = Array(words.dropFirst())
        switch words[0] {
        case "trap", ":", "true": return 0
        case "echo": return output(Array((arguments.joined(separator: " ") + "\n").utf8)) ? 0 : 130
        case "ls", "/bin/ls": return list(arguments, output: output, complain: complain)
        case "dd", "/bin/dd": return copy(arguments, input: input, output: output, errors: errors, complain: complain)
        case "cat", "/bin/cat":
            for path in arguments {
                guard let file = source.open(path) else { return complain("cat: Cannot open \(path): No such file or directory", 2) }
                guard send(file, from: 0, to: file.size, output) else { return 130 }
            }
            return 0
        default: return complain("\(words[0]): not found", 1)
        }
    }

    private func send(_ file: NetworkBootFile, from start: Int, to end: Int, _ output: Output) -> Bool {
        var offset = start
        while offset < end {
            let bytes = file.read(at: offset, count: min(1 << 16, end - offset))
            if bytes.isEmpty { break }
            guard output(bytes) else { return false }
            offset += bytes.count
        }
        return true
    }

    private func copy(_ arguments: [String], input: [UInt8], output: Output, errors: Output, complain: (String, Int) -> Int) -> Int {
        var path: String?, blockSize = 512, skipped = 0, count = Int.max
        for argument in arguments {
            let parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2, parts[0] == "if" { path = parts[1]; continue }
            guard parts.count == 2, let value = Int(parts[1]), value >= 0, value <= 1 << 40 else { return complain("dd: bad arg: \"\(argument)\"", 2) }
            switch parts[0] {
            case "bs", "ibs": blockSize = value
            case "iseek", "skip": skipped = value
            case "count": count = value
            case "obs": break
            default: return complain("dd: bad arg: \"\(argument)\"", 2)
            }
        }
        guard blockSize > 0, blockSize <= 1 << 24 else { return complain("dd: buffer sizes cannot be zero", 2) }
        var size = input.count, file: NetworkBootFile?
        if let path {
            file = source.open(path)
            guard let file else { return complain("dd: cannot open \(path): No such file or directory", 2) }
            size = file.size
        }
        let start = min(size, skipped > size / blockSize ? size : skipped * blockSize)
        let end = count > (size - start) / blockSize ? size : start + count * blockSize
        guard file.map({ send($0, from: start, to: end, output) }) ?? output(Array(input[start..<end])) else { return 130 }
        let records = "\((end - start) / blockSize)+\((end - start) % blockSize == 0 ? 0 : 1) records "
        _ = errors(Array((records + "in\n" + records + "out\n").utf8))
        return 0
    }

    private func list(_ arguments: [String], output: Output, complain: (String, Int) -> Int) -> Int {
        let options = Set(arguments.filter { $0.hasPrefix("-") && $0.count > 1 }.joined().filter { $0 != "-" })
        guard options.isSubset(of: Set("ailngdF1L")) else { return complain("usage: ls -1ailngdFL [files]", 2) }
        var paths = arguments.filter { !$0.hasPrefix("-") || $0.count == 1 }
        if paths.isEmpty { paths = ["."] }
        let isLong = !options.isDisjoint(with: "lng")
        func line(_ name: String, _ entry: NetworkBootEntry) -> String {
            var text = options.contains("i") ? Self.padded(String(entry.identifier), 5, atEnd: false) + " " : ""
            if isLong {
                text += (entry.isDirectory ? "d" : "-") + (0..<9).map { entry.permissions & (0o400 >> $0) != 0 ? String(Array("rwxrwxrwx")[$0]) : "-" }.joined()
                text += Self.padded(entry.isDirectory ? "2" : "1", 5, atEnd: false) + " "
                if !options.contains("g") { text += Self.padded("0", 8, atEnd: true) + " " }
                text += Self.padded("0", 8, atEnd: true) + Self.padded(String(entry.size), 9, atEnd: false) + " " + Self.date(entry.modificationTime) + " "
            }
            return text + name + (options.contains("F") && entry.isDirectory ? "/" : "") + "\n"
        }
        var status = 0
        for path in paths {
            guard let entry = source.entry(at: path) else { status = complain("Cannot access \(path): No such file or directory", 2); continue }
            var text = ""
            if entry.isDirectory, !options.contains("d") {
                if paths.count > 1 { text += path + ":\n" }
                if isLong { text += "total 0\n" }
                let names = (source.names(in: path) ?? []).filter { options.contains("a") || !$0.hasPrefix(".") }
                for name in (options.contains("a") ? [".", ".."] : []) + names {
                    if let entry = source.entry(at: path + "/" + name) { text += line(name, entry) }
                }
            } else {
                text = line(path, entry)
            }
            guard output(Array(text.utf8)) else { return 130 }
        }
        return status
    }

    private static func padded(_ text: String, _ width: Int, atEnd: Bool) -> String {
        let space = String(repeating: " ", count: max(0, width - text.count))
        return atEnd ? text + space : space + text
    }

    private static func date(_ time: Int) -> String {
        var clock = time_t(time), parts = tm(), text = [CChar](repeating: 0, count: 32)
        gmtime_r(&clock, &parts)
        let isRecent = abs(Foundation.time(nil) - clock) < 180 * 86400
        strftime(&text, text.count, isRecent ? "%b %e %H:%M" : "%b %e  %Y", &parts)
        return String(cString: text)
    }
}

/// One remote shell connection, on a thread and a pair of sockets of its own.
final class RemoteInstallShellSession {
    private let shell: RemoteInstallShell, descriptor: Int32
    /// Asks the network for the second connection, to a port of the guest.
    private let openErrorConnection: (UInt16) -> Int32?
    private var errorDescriptor: Int32 = -1
    private var pending = [UInt8]()

    init(source: NetworkBootSource, descriptor: Int32, openErrorConnection: @escaping (UInt16) -> Int32?) {
        (shell, self.descriptor, self.openErrorConnection) = (RemoteInstallShell(source: source), descriptor, openErrorConnection)
    }

    func start() {
        let thread = Thread { [self] in
            serve()
            if errorDescriptor >= 0 { close(errorDescriptor) }
            close(descriptor)
        }
        thread.name = "XIRI remote shell"
        thread.start()
    }

    /// Up to a byte, which is left out; nil at the end of the connection.
    private func readText(until end: UInt8) -> String? {
        while true {
            if let index = pending.firstIndex(of: end) {
                defer { pending.removeSubrange(...index) }
                return String(decoding: pending[..<index], as: UTF8.self)
            }
            guard pending.count < 65536 else { return nil }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = read(descriptor, &buffer, buffer.count)
            guard count > 0 else { return nil }
            pending += buffer[..<count]
        }
    }

    private func serve() {
        guard let portText = readText(until: 0), let port = portText.isEmpty ? 0 : UInt16(portText) else { return }
        if port != 0 {
            guard let opened = openErrorConnection(port) else { return }
            errorDescriptor = opened
        }
        // The user on either side does not matter: everything is read-only.
        guard readText(until: 0) != nil, readText(until: 0) != nil, let command = readText(until: 0) else { return }
        guard write([0], to: descriptor, endsAtInterrupt: false) else { return }
        guard ["/bin/sh", "sh", "exec /bin/sh"].contains(command) else { run(command); return }
        while let line = readText(until: 10) { run(line) }
    }

    private func run(_ line: String) {
        let errors = errorDescriptor >= 0 ? errorDescriptor : descriptor
        // An interrupt that came between two commands has nothing to end.
        _ = wasInterrupted()
        shell.run(line: line, output: { [self] in write($0, to: descriptor, endsAtInterrupt: true) },
                  errors: { [self] in write($0, to: errors, endsAtInterrupt: true) },
                  markOutput: { [self] in write($0, to: descriptor, endsAtInterrupt: false) },
                  markErrors: { [self] in write($0, to: errors, endsAtInterrupt: false) })
    }

    /// The error connection carries the numbers of signals the other way.
    private func wasInterrupted() -> Bool {
        guard errorDescriptor >= 0 else { return false }
        var signals = [UInt8](repeating: 0, count: 16)
        return recv(errorDescriptor, &signals, signals.count, MSG_DONTWAIT) > 0
    }

    private func write(_ bytes: [UInt8], to target: Int32, endsAtInterrupt: Bool) -> Bool {
        var sent = 0
        while sent < bytes.count {
            if endsAtInterrupt {
                var watched = [pollfd(fd: target, events: Int16(POLLOUT), revents: 0), pollfd(fd: errorDescriptor, events: Int16(POLLIN), revents: 0)]
                _ = poll(&watched, 2, -1)
                if watched[1].revents != 0 {
                    // Closed without a signal: nobody reads this any more.
                    if wasInterrupted() || watched[1].revents & Int16(POLLHUP | POLLERR) != 0 { return false }
                }
                guard watched[0].revents != 0 else { continue }
            }
            let count = bytes.withUnsafeBytes { send(target, $0.baseAddress! + sent, bytes.count - sent, endsAtInterrupt ? MSG_DONTWAIT : 0) }
            if count > 0 { sent += count } else if errno != EAGAIN && errno != EINTR { return false }
        }
        return true
    }
}
