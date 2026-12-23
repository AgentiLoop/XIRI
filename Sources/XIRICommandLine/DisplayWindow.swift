// DisplayWindow.swift — shows the graphics board's screen in a macOS window
// and turns key presses into SGI keyboard key numbers.

import AppKit
import XIRI

private final class MetalScreenImageSource: IndigoScreenImageSource {
    let graphics: ExpressGraphics
    let renderer: ExpressGraphicsMetalScanout
    init(graphics: ExpressGraphics, renderer: ExpressGraphicsMetalScanout) {
        self.graphics = graphics
        self.renderer = renderer
    }
    var screenPixelWidth: Int { graphics.screenPixelWidth }
    var screenPixelHeight: Int { graphics.screenPixelHeight }
    var frameBufferGeneration: UInt64 { graphics.frameBufferGeneration }
    func renderTrueColorPixels() -> [UInt32] {
        renderer.renderForPresentation(graphics) ?? graphics.renderTrueColorPixels()
    }
    /// The next frame can differ without new guest drawing.
    var isHoldingExposure: Bool { renderer.isHoldingExposure }
}
/// Holds the picture after a screen copy until the repaint that follows it is
/// over: drawing has paused for 0.1 s, at least 0.5 s after the copy. A guest
/// that animates never pauses, so after 1 s the picture is live again, and
/// further copies are not held until there has been a pause.
struct WindowCopyPresentationGate {
    private var observedGeneration: UInt64?
    private var observedCopyCount = 0
    private var pendingSince: TimeInterval?
    private var lastChange: TimeInterval = 0
    private var guestIsAnimating = false

    mutating func shouldPresent(generation: UInt64, copyCount: Int, now: TimeInterval) -> Bool {
        let initialized = observedGeneration != nil
        if now - lastChange >= 0.1 { guestIsAnimating = false }
        if initialized, copyCount != observedCopyCount, pendingSince == nil, !guestIsAnimating {
            pendingSince = now
        }
        if generation != observedGeneration || copyCount != observedCopyCount {
            lastChange = now
        }
        observedGeneration = generation
        observedCopyCount = copyCount
        guard let start = pendingSince else { return true }
        if now - start >= 1.0 {
            guestIsAnimating = now - lastChange < 0.1
        } else if now - start < 0.5 || now - lastChange < 0.1 {
            return false
        }
        pendingSince = nil
        return true
    }
}

final class IndigoScreenView: NSView {
    let machine: IndigoMachine
    private lazy var displaySource: IndigoScreenImageSource = {
        if let graphics = machine.screenImageSource as? ExpressGraphics,
           let renderer = ExpressGraphicsMetalScanout() {
            return MetalScreenImageSource(graphics: graphics, renderer: renderer)
        }
        return machine.screenImageSource
    }()
    var lastDrawnGeneration: UInt64 = .max

    init(machine: IndigoMachine) {
        self.machine = machine
        super.init(frame: NSRect(x: 0, y: 0, width: machine.screenImageSource.screenPixelWidth,
                                 height: machine.screenImageSource.screenPixelHeight))
        wantsLayer = true
        layer?.magnificationFilter = .nearest
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var mouseTrackingArea: NSTrackingArea?
    private var mouseButtons: UInt = 0
    private var mouseRemainder = NSPoint.zero
    private(set) var isMouseCaptured = false

    private func captureMouse() {
        guard !isMouseCaptured, window?.isKeyWindow == true,
              CGAssociateMouseAndMouseCursorPosition(0) == .success else { return }
        isMouseCaptured = true
        mouseRemainder = .zero
        NSCursor.hide()
        window?.title = "XIRI — SGI Indigo (IP20) — Escape releases mouse"
    }

    @objc func releaseMouseCapture() {
        releaseMouseButtons()
        mouseRemainder = .zero
        guard isMouseCaptured else { return }
        CGAssociateMouseAndMouseCursorPosition(1)
        NSCursor.unhide()
        isMouseCaptured = false
        window?.title = "XIRI — SGI Indigo (IP20) — Click to capture mouse"
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let mouseTrackingArea { removeTrackingArea(mouseTrackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        mouseTrackingArea = area
        window?.acceptsMouseMovedEvents = true
    }

    private func sendMouseMotion(_ event: NSEvent) {
        guard isMouseCaptured, bounds.width > 0, bounds.height > 0 else { return }
        mouseRemainder.x += event.deltaX * CGFloat(machine.screenImageSource.screenPixelWidth) / bounds.width
        mouseRemainder.y -= event.deltaY * CGFloat(machine.screenImageSource.screenPixelHeight) / bounds.height
        let dx = Int(mouseRemainder.x), dy = Int(mouseRemainder.y)
        mouseRemainder.x -= CGFloat(dx); mouseRemainder.y -= CGFloat(dy)
        guard dx != 0 || dy != 0 else { return }
        sendMousePacket(deltaX: dx, deltaY: dy)
    }

    private func sendMousePacket(deltaX: Int = 0, deltaY: Int = 0) {
        machine.keyboardMouseSerialController.channelB.enqueueMouseMovement(
            deltaX: deltaX, deltaY: deltaY,
            left: mouseButtons & 1 != 0, middle: mouseButtons & 4 != 0, right: mouseButtons & 2 != 0)
    }

    private func sendMouseButton(_ event: NSEvent, pressed: Bool) {
        guard event.buttonNumber >= 0, event.buttonNumber < 3 else { return }
        window?.makeFirstResponder(self)
        guard isMouseCaptured else {
            if pressed { captureMouse() }
            return
        }
        let mask = UInt(1) << event.buttonNumber
        guard pressed || mouseButtons & mask != 0 else { return }
        if pressed { mouseButtons |= mask } else { mouseButtons &= ~mask }
        sendMousePacket()
    }

    func releaseMouseButtons() {
        guard mouseButtons != 0 else { return }
        mouseButtons = 0
        mouseRemainder = .zero
        sendMousePacket()
    }

    override func mouseMoved(with event: NSEvent) { sendMouseMotion(event) }
    override func mouseDragged(with event: NSEvent) { sendMouseMotion(event) }
    override func rightMouseDragged(with event: NSEvent) { sendMouseMotion(event) }
    override func otherMouseDragged(with event: NSEvent) { sendMouseMotion(event) }
    override func mouseDown(with event: NSEvent) { sendMouseButton(event, pressed: true) }
    override func mouseUp(with event: NSEvent) { sendMouseButton(event, pressed: false) }
    override func rightMouseDown(with event: NSEvent) { sendMouseButton(event, pressed: true) }
    override func rightMouseUp(with event: NSEvent) { sendMouseButton(event, pressed: false) }
    override func otherMouseDown(with event: NSEvent) { sendMouseButton(event, pressed: true) }
    override func otherMouseUp(with event: NSEvent) { sendMouseButton(event, pressed: false) }

    private var presentationGate = WindowCopyPresentationGate()

    func refreshIfChanged() {
        let generation = machine.screenImageSource.frameBufferGeneration
        if let graphics = machine.expressGraphics {
            guard presentationGate.shouldPresent(generation: generation,
                copyCount: graphics.completedScreenCopyCount, now: ProcessInfo.processInfo.systemUptime) else {
                return
            }
        }
        let isHoldingExposure = (displaySource as? MetalScreenImageSource)?.isHoldingExposure ?? false
        guard generation != lastDrawnGeneration || isHoldingExposure else { return }
        guard let image = ScreenshotWriter.makeImage(displaySource) else { return }
        if let graphics = machine.expressGraphics {
            guard presentationGate.shouldPresent(generation: graphics.frameBufferGeneration,
                copyCount: graphics.completedScreenCopyCount, now: ProcessInfo.processInfo.systemUptime) else {
                return
            }
        }
        lastDrawnGeneration = generation
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = image
        CATransaction.commit()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, isMouseCaptured {
            releaseMouseCapture()
            return
        }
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
        window.title = "XIRI — SGI Indigo (IP20) — Click to capture mouse"
        window.contentView = screenView
        window.contentAspectRatio = screenView.frame.size
        window.delegate = self
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(screenView)
        NotificationCenter.default.addObserver(screenView, selector: #selector(IndigoScreenView.releaseMouseCapture),
                                               name: NSApplication.willTerminateNotification, object: nil)
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            self?.screenView.refreshIfChanged()
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    func windowDidResignKey(_ notification: Notification) {
        screenView.releaseMouseCapture()
    }

    func windowWillClose(_ notification: Notification) {
        screenView.releaseMouseCapture()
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
        // The guest goes on while the window is covered: no App Nap.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                             reason: "running the emulated machine")
        withExtendedLifetime((controller, activity)) { application.run() }
        exit(0)
    }
}
