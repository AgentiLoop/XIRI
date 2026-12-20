// DisplayWindow.swift — shows the Entry graphics screen in a macOS window
// and turns key presses into SGI keyboard key numbers.

import AppKit
import XIRI

final class IndigoScreenView: NSView {
    let machine: IndigoMachine
    var lastDrawnGeneration: UInt64 = .max

    init(machine: IndigoMachine) {
        self.machine = machine
        super.init(frame: NSRect(x: 0, y: 0, width: LightEntryGraphics.screenWidth, height: LightEntryGraphics.screenHeight))
        wantsLayer = true
        layer?.magnificationFilter = .nearest
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var acceptsFirstResponder: Bool { true }

    func refreshIfChanged() {
        let generation = machine.entryGraphics.frameBufferGeneration
        guard generation != lastDrawnGeneration else { return }
        lastDrawnGeneration = generation
        layer?.contents = ScreenshotWriter.makeImage(machine.entryGraphics)
    }

    override func keyDown(with event: NSEvent) {
        let keyboard = machine.keyboard
        switch event.keyCode {
        case 126: keyboard.typeSpecialKey(.up); return
        case 125: keyboard.typeSpecialKey(.down); return
        case 123: keyboard.typeSpecialKey(.left); return
        case 124: keyboard.typeSpecialKey(.right); return
        case 53: keyboard.typeSpecialKey(.escape); return
        case 122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111:
            let functionKeyCodes: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
            keyboard.typeSpecialKey(.functionKey((functionKeyCodes.firstIndex(of: event.keyCode) ?? 0) + 1)); return
        default: break
        }
        guard let characters = event.characters else { return }
        for character in characters.utf8 { keyboard.typeCharacter(character) }
    }
}

final class DisplayWindowController: NSObject, NSWindowDelegate {
    let window: NSWindow
    let screenView: IndigoScreenView
    var refreshTimer: Timer?

    init(machine: IndigoMachine) {
        screenView = IndigoScreenView(machine: machine)
        window = NSWindow(contentRect: screenView.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        super.init()
        window.title = "XIRI — SGI Indigo (IP20)"
        window.contentView = screenView
        window.contentAspectRatio = screenView.frame.size
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(screenView)
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.screenView.refreshIfChanged()
        }
    }

    func windowWillClose(_ notification: Notification) {
        screenView.machine.requestStop(reason: "display window closed")
    }
}

enum DisplayWindowApplication {
    /// Runs the AppKit event loop on the main thread; `emulationLoop` runs on a background thread
    /// and the application terminates when it returns.
    static func run(machine: IndigoMachine, emulationLoop: @escaping () -> Void) -> Never {
        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
        let controller = DisplayWindowController(machine: machine)
        application.activate(ignoringOtherApps: true)
        let emulationThread = Thread {
            emulationLoop()
            DispatchQueue.main.async { NSApplication.shared.terminate(nil) }
        }
        emulationThread.stackSize = 8 << 20
        emulationThread.start()
        withExtendedLifetime(controller) { application.run() }
        exit(0)
    }
}
