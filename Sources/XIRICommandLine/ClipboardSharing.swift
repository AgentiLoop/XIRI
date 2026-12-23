// ClipboardSharing.swift — when text goes between the Mac's clipboard and the guest.

import AppKit
import XIRI

/// Text on its way to the guest's keyboard, a few characters at a time so that
/// no program loses any. It works without a network, in the boot PROM too.
enum PastedText {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var waiting = [UInt8]()
    /// Every hundredth of a second of the guest's.
    private static let charactersAtOnce = 10

    static func add(_ text: String) { lock.withLock { waiting += GuestClipboard.typeable(text) } }

    /// Forgets the rest; false if there was none.
    static func cancel() -> Bool { lock.withLock { defer { waiting.removeAll() }; return !waiting.isEmpty } }

    /// On the emulation thread.
    static func type(on keyboard: SiliconGraphicsKeyboard) {
        let next = lock.withLock {
            guard !waiting.isEmpty, keyboard.isIdle else { return [UInt8]() }
            defer { waiting.removeFirst(min(charactersAtOnce, waiting.count)) }
            return Array(waiting.prefix(charactersAtOnce))
        }
        for character in next { keyboard.typeCharacter(character) }
    }
}

/// On the main thread. The Mac's text is offered to IRIX when its window
/// becomes the active one; what was copied in IRIX is taken along on leaving.
enum ClipboardSharing {
    nonisolated(unsafe) static var pasteboard = NSPasteboard.general
    /// The state of the Mac's clipboard that IRIX has been told of, and what
    /// IRIX's held when the window was entered: that is no news on leaving.
    nonisolated(unsafe) private static var knownChange = -1, knownText: String?
    /// Password managers mark what nobody else should see (nspasteboard.org).
    private static let secretTypes: [NSPasteboard.PasteboardType] = [.init("org.nspasteboard.ConcealedType"), .init("org.nspasteboard.TransientType")]

    static var isPossible: Bool { sharesClipboard && guestClipboard != nil }

    static func windowWasEntered() {
        guard isPossible else { return }
        if pasteboard.changeCount != knownChange {
            knownChange = pasteboard.changeCount
            if pasteboard.availableType(from: [.string]) != nil, pasteboard.availableType(from: secretTypes) == nil {
                let change = knownChange
                // Read only when a program of the guest pastes.
                guestClipboard?.offer {
                    DispatchQueue.main.sync { pasteboard.changeCount == change ? pasteboard.string(forType: .string) : nil }
                }
            }
        }
        guestClipboard?.fetch(.clipboard) { result in
            DispatchQueue.main.async { knownText = try? result.get() }
        }
    }

    static func windowWasLeft() {
        guard isPossible else { return }
        guestClipboard?.fetch(.clipboard) { result in
            guard case .success(let text) = result else { return }
            DispatchQueue.main.async {
                // A clipboard program of the guest may have taken over the Mac's own text.
                guard text != knownText, pasteboard.string(forType: .string).map(GuestClipboard.withGuestCharacters) != text else { return }
                put(text)
            }
        }
    }

    static func copyMarkedText(orTell tell: @escaping (String) -> Void) {
        guard isPossible else { return }
        guestClipboard?.fetch(.marked) { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let text): put(text)
                case .failure(.noServer), .failure(.refused): tell(result.explanation + " IRIX needs a network address (see “Network” in the README), and somebody has to be logged in.")
                case .failure: tell(result.explanation)
                }
            }
        }
    }

    private static func put(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        (knownChange, knownText) = (pasteboard.changeCount, text)
    }
}

private extension Result where Success == String, Failure == GuestClipboard.Failure {
    var explanation: String { if case .failure(let failure) = self { return failure.localizedDescription }; return "" }
}
