// Standalone AppKit regression; run in a logged-in macOS GUI session.
// After `swift build -c release`, compile this main.swift with
// Sources/XIRICommandLine/{DisplayWindow,ScreenshotWriter}.swift,
// -I .build/release and .build/release/libXIRI.a, then run the executable.
import AppKit
import XIRI

let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let machine = try IndigoMachine(configuration: .init())
let controller = DisplayWindowController(machine: machine)
var failures = 0
for mode: RunLoop.Mode in [.default, .eventTracking, .modalPanel] {
    controller.screenView.lastDrawnGeneration = .max
    let deadline = Date().addingTimeInterval(0.3)
    while Date() < deadline {
        _ = RunLoop.main.run(mode: mode, before: deadline)
    }
    let refreshed = controller.screenView.lastDrawnGeneration == machine.entryGraphics.frameBufferGeneration
        && controller.screenView.layer?.contents != nil
    print("\(mode.rawValue): refreshed=\(refreshed)")
    if !refreshed { failures += 1 }
}
controller.refreshTimer?.invalidate()
controller.window.orderOut(nil)
exit(failures == 0 ? 0 : 1)
