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

/// Takes discs and tapes dropped on a machine's window.
class MachineView: NSView {
    let machine: IndigoMachine

    init(machine: IndigoMachine, frame: NSRect) {
        self.machine = machine
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }

    /// The controller's; called with an image dropped on the screen.
    var discWasDropped: ((URL) -> Void)?

    private func droppedFile(_ sender: NSDraggingInfo) -> URL? {
        guard machine.compactDiscReader != nil || machine.tapeDrive != nil,
              let files = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
              files.count == 1 else { return nil }
        return files[0]
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { droppedFile(sender) == nil ? [] : .copy }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let file = droppedFile(sender) else { return false }
        // Not from inside the drag: a message box would hold up the Finder.
        DispatchQueue.main.async { [weak self] in self?.discWasDropped?(file) }
        return true
    }

    required init?(coder: NSCoder) { fatalError("not used") }
}

final class IndigoScreenView: MachineView, NSMenuItemValidation {
    private lazy var displaySource: IndigoScreenImageSource = {
        if let graphics = machine.screenImageSource as? ExpressGraphics,
           let renderer = ExpressGraphicsMetalScanout() {
            return MetalScreenImageSource(graphics: graphics, renderer: renderer)
        }
        return machine.screenImageSource
    }()
    var lastDrawnGeneration: UInt64 = .max

    init(machine: IndigoMachine) {
        super.init(machine: machine, frame: NSRect(x: 0, y: 0, width: machine.screenImageSource.screenPixelWidth,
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
        window?.title = "\(machineTitle) — Escape releases mouse"
    }

    @objc func releaseMouseCapture() {
        releaseMouseButtons()
        mouseRemainder = .zero
        guard isMouseCaptured else { return }
        CGAssociateMouseAndMouseCursorPosition(1)
        NSCursor.unhide()
        isMouseCaptured = false
        window?.title = "\(machineTitle) — Click to capture mouse"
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

    // MARK: Copy and paste. ⌘ is not a key of the guest's.

    @objc func copy(_ sender: Any?) {
        ClipboardSharing.copyMarkedText { [weak self] problem in
            guard let window = self?.window else { return }
            self?.releaseMouseCapture()
            let alert = NSAlert()
            alert.messageText = "Nothing was copied."
            alert.informativeText = problem
            alert.beginSheetModal(for: window)
        }
    }

    @objc func paste(_ sender: Any?) {
        if let text = ClipboardSharing.pasteboard.string(forType: .string) { PastedText.add(text) }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)): return ClipboardSharing.isPossible
        case #selector(paste(_:)): return ClipboardSharing.pasteboard.availableType(from: [.string]) != nil
        default: return true
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, PastedText.cancel() { return }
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

/// How the machine's window is called.
private var machineTitle: String { appMachine?.settings.name ?? "XIRI — SGI Indigo (IP20)" }

final class DisplayWindowController: NSObject, NSWindowDelegate, NSApplicationDelegate, NSMenuItemValidation {
    let machine: IndigoMachine
    let window: NSWindow
    /// None on a machine without a graphics board: its window is the serial console's.
    private let screenView: IndigoScreenView?
    private var refreshTimer: Timer?

    init(machine: IndigoMachine) {
        self.machine = machine
        if machine.configuration.hasEntryGraphics {
            let view = IndigoScreenView(machine: machine)
            screenView = view
            window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            super.init()
            window.title = "\(machineTitle) — Click to capture mouse"
            window.contentView = view
            window.contentAspectRatio = view.frame.size
            window.center()
            NotificationCenter.default.addObserver(view, selector: #selector(IndigoScreenView.releaseMouseCapture),
                                                   name: NSApplication.willTerminateNotification, object: nil)
            let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak view] _ in view?.refreshIfChanged() }
            RunLoop.main.add(timer, forMode: .common)
            refreshTimer = timer
        } else {
            let console = SerialConsoleWindow(machine: machine, title: machineTitle)
            screenView = nil
            window = console.window
            super.init()
            serialConsole = console
        }
        window.delegate = self
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(window.contentView)
        (window.contentView as? MachineView)?.discWasDropped = { [weak self] file in self?.changeDisc(to: file) }
        installMenus()
    }

    private func releaseMouse() { screenView?.releaseMouseCapture() }

    // MARK: Menus

    private let ejectItem = NSMenuItem(title: "Eject", action: #selector(ejectDisc), keyEquivalent: "")

    private let ejectTapeItem = NSMenuItem(title: "Eject", action: #selector(ejectTape), keyEquivalent: "")

    /// Few key equivalents: the keyboard belongs to the guest.
    private func installMenus() {
        let applicationMenu = NSMenu()
        if appMachine != nil {
            for item in MachineLibraryWindow.applicationItems() { applicationMenu.addItem(item) }
            applicationMenu.insertItem(withTitle: "Open Another Machine…", action: #selector(openLibrary), keyEquivalent: "", at: 2).target = self
            applicationMenu.insertItem(.separator(), at: 3)
        }
        applicationMenu.addItem(withTitle: "Quit XIRI", action: #selector(quit), keyEquivalent: "q").target = self
        let machineMenu = NSMenu(title: "Machine")
        for (title, action) in [("Save State…", #selector(chooseSave)), ("Restore State…", #selector(chooseRestore)), ("Save State and Quit…", #selector(chooseSaveAndQuit))] {
            machineMenu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        machineMenu.addItem(.separator())
        if screenView != nil {
            machineMenu.addItem(withTitle: "Serial Console", action: #selector(showSerialConsole), keyEquivalent: "t").target = self
            machineMenu.addItem(.separator())
        }
        machineMenu.addItem(withTitle: "Full Speed", action: #selector(changeSpeed), keyEquivalent: "").target = self
        machineMenu.addItem(.separator())
        machineMenu.addItem(withTitle: "Show Prints", action: #selector(showPrints), keyEquivalent: "").target = self
        machineMenu.addItem(withTitle: "Choose Folder for Prints…", action: #selector(choosePrintFolder), keyEquivalent: "").target = self
        // Neither can reach the guest.
        UserDefaults.standard.register(defaults: ["NSDisabledDictationMenuItem": true, "NSDisabledCharacterPaletteMenuItem": true])
        // Without a target: the text fields of a panel want them too.
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Copy", action: #selector(IndigoScreenView.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(IndigoScreenView.paste(_:)), keyEquivalent: "v")
        // Of the serial console; the guest's screen has no such thing.
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let discMenu = NSMenu(title: "CD-ROM")
        discMenu.addItem(withTitle: "Insert Disc Image…", action: #selector(chooseDisc), keyEquivalent: "").target = self
        ejectItem.target = self
        discMenu.addItem(ejectItem)
        let tapeMenu = NSMenu(title: "Tape")
        for (title, action) in [("New Tape…", #selector(makeTape)), ("Insert Tape…", #selector(chooseTape))] {
            tapeMenu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        ejectTapeItem.target = self
        tapeMenu.addItem(ejectTapeItem)
        let mainMenu = NSMenu()
        for menu in [applicationMenu, editMenu, machineMenu, discMenu] + (machine.tapeDrive == nil ? [] : [tapeMenu]) {
            let item = NSMenuItem()
            item.submenu = menu
            mainMenu.addItem(item)
        }
        NSApplication.shared.mainMenu = mainMenu
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let drive = machine.compactDiscReader
        if item === ejectItem {
            let name = drive?.imagePath.map { "“" + URL(fileURLWithPath: $0).lastPathComponent + "”" }
            item.title = name.map { "Eject " + $0 } ?? "Eject"
            return name != nil
        }
        if item === ejectTapeItem {
            let name = machine.tapeDrive?.tapePath.map { "“" + URL(fileURLWithPath: $0).lastPathComponent + "”" }
            item.title = name.map { "Eject " + $0 } ?? "Eject"
            return name != nil
        }
        if item.action == #selector(changeSpeed) { item.state = runsAtFullSpeed ? .on : .off }
        if item.action == #selector(showPrints) { return printFolder != nil }
        return item.action != #selector(chooseDisc) || drive != nil
    }

    @objc private func openLibrary() {
        releaseMouse()
        MachineLibraryWindow.open()
    }

    private lazy var serialConsole = SerialConsoleWindow(machine: machine, title: "\(machineTitle) — Serial Console")

    @objc private func showSerialConsole() {
        releaseMouse()
        serialConsole.show()
    }

    /// For long work such as an installation. The next start is at real speed again.
    @objc private func changeSpeed() { EmulationThread.perform { runsAtFullSpeed.toggle() } }

    // MARK: Ending

    /// Set once the machine is to stop, or has.
    private var isEnding = false
    /// Whether the app shows its library when the machine has stopped.
    private var returnsToLibrary = false
    /// The Mac waits for an answer: it logs out, or Quit was chosen in the Dock.
    private var owesReply = false

    @objc private func quit() { end(reason: "quit from the menu", returnsToLibrary: false) }

    /// From the command line the machine stops at once. The app offers to save it.
    private func end(reason: String, returnsToLibrary: Bool) {
        guard !isEnding else { return }
        func stop() {
            isEnding = true
            self.returnsToLibrary = returnsToLibrary
            machine.requestStop(reason: reason)
        }
        guard let appMachine else { return stop() }
        releaseMouse()
        // Asked already, or some other question is open.
        guard window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "Save “\(appMachine.settings.name)” as it is now?"
        alert.informativeText = "It then goes on from here next time. Turning it off is like pulling the plug: do that only after shutting IRIX down."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Turn Off").hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            switch response {
            case .alertFirstButtonReturn:
                EmulationThread.perform {
                    let problem = saveMachine(to: appMachine.savedStatePath)
                    DispatchQueue.main.async {
                        if let problem { self?.refuse(); self?.tell("The machine could not be saved.", problem) } else { stop() }
                    }
                }
            case .alertThirdButtonReturn: stop()
            default: self?.refuse()
            }
        }
    }

    private func refuse() {
        if owesReply { NSApplication.shared.reply(toApplicationShouldTerminate: false) }
        owesReply = false
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard appMachine != nil, !isEnding else { return true }
        end(reason: "display window closed", returnsToLibrary: true)
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if hasStopped { return .terminateNow }
        guard window.attachedSheet == nil || isEnding else { return .terminateCancel }
        owesReply = true
        end(reason: "quit", returnsToLibrary: false)
        return .terminateLater
    }

    private var hasStopped = false

    /// On the main thread, after the last instruction.
    func machineHasStopped() {
        hasStopped = true
        if let appMachine {
            if screenView != nil { _ = ScreenshotWriter.writePortableNetworkGraphic(machine.screenImageSource, to: appMachine.picturePath) }
            else { serialConsole.writePicture(to: appMachine.picturePath) }
            if !isEnding {
                releaseMouse()
                let alert = NSAlert()
                alert.messageText = "“\(appMachine.settings.name)” has stopped."
                alert.informativeText = machine.stopReason ?? ""
                alert.runModal()
                returnsToLibrary = true
            }
            if returnsToLibrary { MachineLibraryWindow.open() }
        }
        if owesReply { NSApplication.shared.reply(toApplicationShouldTerminate: true) } else { NSApplication.shared.terminate(nil) }
    }

    /// What the restore before the first frame has to say.
    func tellRestoreNotes() {
        guard appMachine != nil, !restoreNotes.isEmpty else { return }
        tell("The hard disk had changed since the machine was saved.", restoreNotes.joined(separator: "\n"))
    }

    // MARK: Printing

    /// Nil before the first print, or when the prints go to a printer.
    private var printFolder: String? {
        guard case .folder(let folder) = printOutput.destination, FileManager.default.fileExists(atPath: folder) else { return nil }
        return folder
    }

    @objc private func showPrints() {
        guard let printFolder else { return }
        releaseMouse()
        NSWorkspace.shared.open(URL(fileURLWithPath: printFolder))
    }

    @objc private func choosePrintFolder() {
        releaseMouse()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = "What the Indigo prints on its parallel port goes to this folder."
        panel.prompt = "Choose"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let folder = panel.url else { return }
            EmulationThread.perform { connectPrinter(folder.path) }
        }
    }

    // MARK: Saved states

    @objc private func chooseSave() { askWhereToSave(quits: false) }
    @objc private func chooseSaveAndQuit() { askWhereToSave(quits: true) }

    private func askWhereToSave(quits: Bool) {
        releaseMouse()
        let panel = NSSavePanel()
        panel.message = "The machine goes on from here later: Restore State, or xiri --resume."
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        panel.nameFieldStringValue = "Indigo \(formatter.string(from: Date())).\(SavedMachine.folderExtension)"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let folder = panel.url else { return }
            EmulationThread.perform {
                let problem = saveMachine(to: folder.path)
                if let problem { self?.tell("The machine could not be saved.", problem) }
                else if quits { self?.machine.requestStop(reason: "saved to \(folder.path)") }
            }
        }
    }

    @objc private func chooseRestore() {
        releaseMouse()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose a saved machine. What this one is doing now ends."
        panel.prompt = "Restore"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let folder = panel.url else { return }
            EmulationThread.perform {
                if let problem = restoreMachine(from: folder.path) { self?.tell("The machine could not be restored.", problem) }
            }
        }
    }

    /// From any thread.
    private func tell(_ message: String, _ detail: String) {
        DispatchQueue.main.async { [self] in
            let alert = NSAlert()
            alert.messageText = message
            alert.informativeText = detail
            alert.beginSheetModal(for: window)
        }
    }

    @objc private func ejectDisc() { changeDisc(to: nil) }

    @objc private func chooseDisc() {
        releaseMouse()
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.message = "Choose a CD-ROM image for the Indigo’s drive, or a folder of songs to make an audio CD of."
        panel.prompt = "Insert"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let file = panel.url else { return }
            panel.orderOut(nil)
            self?.changeDisc(to: file)
        }
    }

    /// Puts a disc in the drive, or takes it out if `file` is nil.
    private func changeDisc(to file: URL?, force: Bool = false) {
        if let file, file.pathExtension.lowercased() == "tap", machine.tapeDrive != nil { return changeTape(to: file) }
        guard let drive = machine.compactDiscReader else { return }
        do {
            if let file { try drive.insertDisc(imagePath: file.path, force: force) } else { try drive.ejectDisc(force: force) }
        } catch {
            releaseMouse()
            let alert = NSAlert()
            let isLocked = error is SCSIStorageDevice.DiscChangeError
            if isLocked {
                alert.messageText = "IRIX is using the disc."
                alert.informativeText = "Eject it there first: from its icon on the desktop, or with the command “eject”. Taking it out now can confuse programs that read from it."
                alert.addButton(withTitle: "Cancel")
                alert.addButton(withTitle: "Take It Out Anyway")
            } else {
                alert.messageText = "The disc image could not be read."
                alert.informativeText = error.localizedDescription
            }
            alert.beginSheetModal(for: window) { [weak self] response in
                if isLocked, response == .alertSecondButtonReturn { self?.changeDisc(to: file, force: true) }
            }
        }
    }

    // MARK: Tapes

    @objc private func ejectTape() { changeTape(to: nil) }

    @objc private func makeTape() {
        releaseMouse()
        let panel = NSSavePanel()
        panel.message = "The new tape goes into the Indigo’s drive."
        panel.nameFieldStringValue = "Backup.tap"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let file = panel.url else { return }
            panel.orderOut(nil)
            do {
                // The panel has asked about replacing one that is there.
                guard self?.machine.tapeDrive?.tapePath != file.path else { throw CocoaError(.fileWriteFileExists) }
                try Data().write(to: file, options: .atomic)
            } catch {
                self?.tell("The tape could not be made.", error.localizedDescription)
                return
            }
            self?.changeTape(to: file)
        }
    }

    @objc private func chooseTape() {
        releaseMouse()
        let panel = NSOpenPanel()
        panel.message = "Choose a tape (.tap), or a file such as a tar archive to be read from tape."
        panel.prompt = "Insert"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let file = panel.url else { return }
            panel.orderOut(nil)
            self?.changeTape(to: file)
        }
    }

    private func changeTape(to file: URL?, force: Bool = false) {
        guard let drive = machine.tapeDrive else { return }
        do {
            if let file { try drive.insertTape(path: file.path, force: force) } else { try drive.ejectTape(force: force) }
        } catch {
            releaseMouse()
            guard error is SCSIStorageDevice.DiscChangeError else { return tell("The tape could not be used.", error.localizedDescription) }
            let alert = NSAlert()
            alert.messageText = "IRIX is using the tape."
            alert.informativeText = "Wait until the program is done, or eject it there with “mt unload”. A backup that is interrupted now is incomplete."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Take It Out Anyway")
            alert.beginSheetModal(for: window) { [weak self] response in
                if response == .alertSecondButtonReturn { self?.changeTape(to: file, force: true) }
            }
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        releaseMouse()
        if screenView != nil { ClipboardSharing.windowWasLeft() }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // Without a screen there is no desktop to share with.
        if screenView != nil { ClipboardSharing.windowWasEntered() }
    }

    func windowWillClose(_ notification: Notification) {
        releaseMouse()
        machine.requestStop(reason: "display window closed")
    }
}

enum DisplayWindowApplication {
    /// Runs the AppKit event loop on the main thread; `emulationLoop` runs on a background thread
    /// and the application terminates when it returns.
    static func run(machine: IndigoMachine, emulationLoop: @escaping () -> Void) -> Never {
        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
        let controller = DisplayWindowController(machine: machine)
        application.delegate = controller
        controller.tellRestoreNotes()
        application.activate(ignoringOtherApps: true)
        let emulationThread = Thread {
            emulationLoop()
            DispatchQueue.main.async { controller.machineHasStopped() }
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
