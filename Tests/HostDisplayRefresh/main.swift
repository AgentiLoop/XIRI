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

func check(_ condition: Bool, _ label: String) {
    print("\(condition ? "PASS" : "FAIL"): \(label)")
    if !condition { failures += 1 }
}

var gate = WindowCopyPresentationGate()
check(gate.shouldPresent(generation: 0, copyCount: 7, now: 0), "initial image is immediate")
check(gate.shouldPresent(generation: 1, copyCount: 7, now: 0.01), "ordinary animation is immediate")
check(!gate.shouldPresent(generation: 2, copyCount: 8, now: 0.02), "copy frame is held")
check(!gate.shouldPresent(generation: 2, copyCount: 8, now: 0.2), "expose scheduling gap is held")
check(!gate.shouldPresent(generation: 3, copyCount: 8, now: 0.4), "partial repaint is held")
check(!gate.shouldPresent(generation: 4, copyCount: 8, now: 0.45), "last repaint begins quiet interval")
check(gate.shouldPresent(generation: 4, copyCount: 8, now: 0.56), "settled image is published")
check(gate.shouldPresent(generation: 5, copyCount: 8, now: 0.57), "animation resumes without delay")
check(!gate.shouldPresent(generation: 6, copyCount: 9, now: 1), "second move is held")
for frame in 1...29 {
    check(!gate.shouldPresent(generation: UInt64(6 + frame), copyCount: 9 + frame,
                             now: 1 + Double(frame) / 30), "continuous copy held within bound \(frame)")
}
check(!gate.shouldPresent(generation: 36, copyCount: 39, now: 2.01) && gate.shouldBlank,
      "continuous copies blank instead of exposing unfinished pixels")
for frame in 1...90 {
    check(!gate.shouldPresent(generation: UInt64(36 + frame), copyCount: 39,
                             now: 2.01 + Double(frame) / 30) && gate.shouldBlank,
          "long expose repaint stays blank \(frame)")
}
check(gate.shouldPresent(generation: 126, copyCount: 39, now: 5.12) && !gate.shouldBlank,
      "settled repaint restores presentation after more than four seconds")
check(gate.shouldPresent(generation: 127, copyCount: 39, now: 5.13),
      "ordinary animation resumes immediately after blanking")

var configuration = IndigoMachine.Configuration()
configuration.usesExperimentalXS24 = true
let xs24 = try IndigoMachine(configuration: configuration)
let graphics = xs24.expressGraphics!
let view = IndigoScreenView(machine: xs24)
view.refreshIfChanged()
let initialGeneration = view.lastDrawnGeneration
check(graphics.writeRegister(offset: 0x6a078, byteCount: 4, value: 0), "start command engine")
func command(_ entry: UInt32, _ words: [UInt64]) {
    for (index, word) in words.enumerated() {
        check(graphics.writeRegister(offset: 0x40000 + (index == 0 ? entry : 0x1df) * 4,
                                     byteCount: 4, value: word), "accept command word")
    }
}
let copies = graphics.completedScreenCopyCount
command(331, [0x1004])
command(332, [0, 0xffffff, 3, 0])
command(340, [2, 16, 10, 10, 2, 2, 20, 20])
check(graphics.completedScreenCopyCount == copies + 1, "completed copy signal advances")
view.refreshIfChanged()
check(view.lastDrawnGeneration == initialGeneration, "native view retains previous image during copy")
Thread.sleep(forTimeInterval: 0.61)
view.refreshIfChanged()
check(view.lastDrawnGeneration == graphics.frameBufferGeneration, "native view publishes settled copy")
command(340, [2, 16, 20, 20, 2, 2, 10, 10])
view.refreshIfChanged()
for _ in 0..<14 {
    Thread.sleep(forTimeInterval: 0.08)
    command(304, [0, 0, 0, 1, 1])
    view.refreshIfChanged()
}
check(view.layer?.contents == nil && view.lastDrawnGeneration == .max,
      "native view blanks a still-active repaint after the retention bound")
Thread.sleep(forTimeInterval: 0.15)
view.refreshIfChanged()
check(view.layer?.contents != nil && view.lastDrawnGeneration == graphics.frameBufferGeneration,
      "native view restores the settled image after blanking")

// Optional replay of the captured four-move Showcase sequence. File timestamps
// are sample times, not a claim of uninterrupted live-window verification.
if CommandLine.arguments.count == 2 {
    let directory = URL(fileURLWithPath: CommandLine.arguments[1])
    func sample(_ name: String) throws -> (Data, TimeInterval) {
        let url = directory.appendingPathComponent(name)
        let image = NSBitmapImageRep(data: try Data(contentsOf: url))!
        let pixels = Data(bytes: image.bitmapData!, count: image.bytesPerRow * image.pixelsHigh)
        let date = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate!
        return (pixels, date.timeIntervalSinceReferenceDate)
    }
    for move in 0..<4 {
        let before = try sample("\(move)-before.png")
        let final = try sample("\(move)-final.png")
        var replay = WindowCopyPresentationGate()
        var generation: UInt64 = 0
        var previous = before.0
        var published = before.0
        var rejected = 0
        _ = replay.shouldPresent(generation: 0, copyCount: 0, now: before.1)
        for frame in 0..<40 {
            let current = try sample(String(format: "%d-%02d.png", move, frame))
            if current.0 != previous { generation += 1 }
            let transient = current.0 != before.0 && current.0 != final.0
            if replay.shouldPresent(generation: generation, copyCount: generation == 0 ? 0 : 1, now: current.1) {
                published = current.0
                check(!transient, "replay move \(move) publishes no sampled transient at \(frame)")
            } else if transient { rejected += 1 }
            previous = current.0
        }
        check(rejected > 0 && published == final.0, "replay move \(move) rejects artifacts and reaches exact final image")
    }
}
exit(failures == 0 ? 0 : 1)
