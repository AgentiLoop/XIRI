// Standalone AppKit input regression; run in a logged-in macOS GUI session.
// After `swift build -c release`, compile this main.swift with
// Sources/XIRICommandLine/{DisplayWindow,ScreenshotWriter}.swift,
// -I .build/release and .build/release/libXIRI.a, then run the executable.
// Events are delivered to the view's handlers, not injected into the OS.
import AppKit
import XIRI

func runRegression() throws -> Int32 {
    let application = NSApplication.shared
    if let session = CGSessionCopyCurrentDictionary() as? [String: Any],
       (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true {
        print("BLOCKED: unlock the macOS GUI session to run host capture checks (exit 77)")
        return 77
    }
    application.setActivationPolicy(.regular)
    application.finishLaunching()
    let machine = try IndigoMachine(configuration: .init())
    let controller = DisplayWindowController(machine: machine)
    let view = controller.screenView
    let serial = machine.keyboardMouseSerialController
    let otherWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                               styleMask: [.titled], backing: .buffered, defer: false)
    var failures = 0
    var checks = 0
    defer {
        view.releaseMouseCapture()
        controller.refreshTimer?.invalidate()
        controller.window.orderOut(nil)
        otherWindow.orderOut(nil)
    }
    func check(_ condition: Bool, _ label: String) {
        checks += 1
        if !condition { failures += 1; print("FAIL: \(label)") }
    }
    func waitUntil(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(2)
        while !condition() && Date() < deadline {
            if let event = application.nextEvent(matching: .any, until: Date().addingTimeInterval(0.01),
                                                 inMode: .default, dequeue: true) {
                application.sendEvent(event)
            }
        }
        return condition()
    }
    func drain(_ channelA: Bool = false) -> [UInt8] {
        let control: UInt32 = channelA ? 0xb : 3
        let data: UInt32 = channelA ? 0xf : 7
        var bytes: [UInt8] = []
        for _ in 0..<100_000 {
            guard (serial.readRegister(offset: control, byteCount: 1)! & 1) != 0 else { return bytes }
            bytes.append(UInt8(serial.readRegister(offset: data, byteCount: 1)!))
        }
        check(false, "SCC queue did not drain within bound")
        return bytes
    }
    func button(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                          windowNumber: controller.window.windowNumber, context: nil,
                          eventNumber: 0, clickCount: 1, pressure: 1)!
    }
    func motion(_ type: CGEventType = .mouseMoved, _ dx: Int, _ dy: Int) -> NSEvent {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero,
                            mouseButton: type == .rightMouseDragged ? .right : .left)!
        event.setIntegerValueField(.mouseEventDeltaX, value: Int64(dx))
        event.setIntegerValueField(.mouseEventDeltaY, value: Int64(dy))
        return NSEvent(cgEvent: event)!
    }
    func movement(_ bytes: [UInt8], header: UInt8, x: Int, y: Int, _ label: String) {
        check(bytes.count % 5 == 0 && !bytes.isEmpty, "\(label): complete packets")
        var totalX = 0, totalY = 0
        for start in stride(from: 0, to: bytes.count - bytes.count % 5, by: 5) {
            check(bytes[start] == header, "\(label): buttons")
            for offset in 1...4 { check(bytes[start + offset] & 0xf8 != 0x80, "\(label): payload synchronization") }
            totalX += Int(Int8(bitPattern: bytes[start + 1])) + Int(Int8(bitPattern: bytes[start + 3]))
            totalY += Int(Int8(bitPattern: bytes[start + 2])) + Int(Int8(bitPattern: bytes[start + 4]))
        }
        check(totalX == x && totalY == y, "\(label): conserved displacement (\(totalX),\(totalY))")
    }
    application.activate(ignoringOtherApps: true)
    controller.window.makeKeyAndOrderFront(nil)
    guard waitUntil({ application.isActive && controller.window.isKeyWindow }) else {
        print("FAIL: GUI session did not activate the test window")
        return 1
    }
    view.mouseMoved(with: motion(.mouseMoved, 20, 30))
    check(drain().isEmpty, "uncaptured motion is ignored")
    view.mouseDown(with: button(.leftMouseDown))
    check(view.isMouseCaptured, "first click captures")
    view.mouseUp(with: button(.leftMouseUp))
    check(drain().isEmpty, "capture click is not sent to guest")
    guard view.isMouseCaptured else { return 1 }

    // Large alternating motion crosses the formerly problematic -127/-128 boundary.
    for index in 0..<1024 {
        let dx = index % 2 == 0 ? -128 : 127
        let dy = index % 2 == 0 ? 127 : -128
        view.mouseMoved(with: motion(.mouseMoved, dx, dy))
        movement(drain(), header: 0x87, x: dx, y: -dy, "motion \(index)")
        if index % 64 == 0 {
            _ = RunLoop.main.run(mode: .eventTracking, before: Date().addingTimeInterval(0.01))
        }
    }
    check(view.isMouseCaptured, "capture survives sustained motion")

    // Fractional guest displacement accumulates rather than being discarded.
    view.setBoundsSize(NSSize(width: 2048, height: 1536))
    view.mouseMoved(with: motion(.mouseMoved, 1, 1))
    check(drain().isEmpty, "half-pixel motion is retained")
    view.mouseMoved(with: motion(.mouseMoved, 1, 1))
    movement(drain(), header: 0x87, x: 1, y: -1, "scaled motion")
    view.setBoundsSize(NSSize(width: 1024, height: 768))

    view.mouseDown(with: button(.leftMouseDown))
    check(drain() == [0x83, 0, 0, 0, 0], "left down")
    view.rightMouseDown(with: button(.rightMouseDown))
    check(drain() == [0x82, 0, 0, 0, 0], "left and right down")
    view.otherMouseDown(with: button(.otherMouseDown))
    check(drain() == [0x80, 0, 0, 0, 0], "all three buttons down")
    view.mouseDragged(with: motion(.leftMouseDragged, -127, 128))
    view.rightMouseDragged(with: motion(.rightMouseDragged, 127, -128))
    view.otherMouseDragged(with: motion(.otherMouseDragged, 20, 30))
    movement(drain(), header: 0x80, x: 20, y: -30, "all drag handlers")
    view.otherMouseUp(with: button(.otherMouseUp))
    check(drain() == [0x82, 0, 0, 0, 0], "middle up")
    view.rightMouseUp(with: button(.rightMouseUp))
    check(drain() == [0x83, 0, 0, 0, 0], "right up")

    let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                  windowNumber: controller.window.windowNumber, context: nil,
                                  characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                  isARepeat: false, keyCode: 53)!
    view.keyDown(with: escape)
    check(!view.isMouseCaptured, "Escape releases capture")
    check(drain() == [0x87, 0, 0, 0, 0], "Escape releases held button")
    check(drain(true).isEmpty, "capture-release Escape is not sent to guest keyboard")
    view.mouseUp(with: button(.leftMouseUp))
    check(drain().isEmpty, "late mouse-up after Escape is ignored")

    for cycle in 0..<16 {
        controller.window.makeKeyAndOrderFront(nil)
        check(waitUntil { controller.window.isKeyWindow }, "cycle \(cycle): key window restored")
        view.mouseDown(with: button(.leftMouseDown))
        view.mouseUp(with: button(.leftMouseUp))
        check(view.isMouseCaptured && drain().isEmpty, "cycle \(cycle): recapture")
        view.mouseDown(with: button(.leftMouseDown))
        check(drain() == [0x83, 0, 0, 0, 0], "cycle \(cycle): button down")
        otherWindow.makeKeyAndOrderFront(nil)
        check(waitUntil { !controller.window.isKeyWindow && !view.isMouseCaptured }, "cycle \(cycle): focus loss releases capture")
        check(drain() == [0x87, 0, 0, 0, 0], "cycle \(cycle): focus loss releases buttons")
        view.mouseMoved(with: motion(.mouseMoved, 200, 200))
        check(drain().isEmpty, "cycle \(cycle): inactive motion ignored")
    }
    controller.window.makeKeyAndOrderFront(nil)
    check(waitUntil { controller.window.isKeyWindow }, "key window before close")
    view.mouseDown(with: button(.leftMouseDown))
    view.mouseUp(with: button(.leftMouseUp))
    view.mouseDown(with: button(.leftMouseDown))
    check(drain() == [0x83, 0, 0, 0, 0], "held button before close")
    controller.window.performClose(nil)
    check(!view.isMouseCaptured, "close releases capture")
    check(drain() == [0x87, 0, 0, 0, 0], "close releases buttons")
    check(machine.stopReason == "display window closed", "close stops emulation")
    print("Host mouse handler/SCC regression: \(checks) checks, \(failures) failures")
    return failures == 0 ? 0 : 1
}

exit(try runRegression())
