// Runs IRIX behind the real IndigoScreenView without a visible window, opens programs at random and checks that X answers and the picture stays live.
// Build: swiftc -O -I .build/release Tests/WindowSoak/main.swift Sources/XIRICommandLine/{ClipboardSharing,DisplayWindow,MachineLibrary,MachineLibraryWindow,PrintOutput,ScreenshotWriter,SerialConsoleWindow}.swift .build/release/libXIRI.a -o soak
// Use copies of the disk and NVRAM: PROM NVRAM DISK PICTURE-PREFIX paced|fast SECONDS lg1|xs24|xs24z SEED. The disk needs a guest account without a password.
import AppKit
import XIRI
setvbuf(stdout, nil, _IOLBF, 0)
// What the window's sources expect from the rest of the program: no clipboard, no saving.
let sharesClipboard = false
var guestClipboard: GuestClipboard?
enum EmulationThread { static func perform(_ body: @escaping () -> Void) {} }
func saveMachine(to name: String) -> String? { nil }
func restoreMachine(from name: String) -> String? { nil }
let printOutput = PrintOutput(.init(NSTemporaryDirectory() + "xiri-soak-prints")) { print($0) }
func connectPrinter(_ name: String) {}
var appMachine: LibraryMachine?
var runsAtFullSpeed = false
var restoreNotes = [String]()
let a = CommandLine.arguments, paced = a[5] == "paced"
var c = IndigoMachine.Configuration()
c.bootPROMImagePath = a[1]; c.nonvolatileMemoryImagePath = a[2]; c.scsiDevices.append((1, a[3], .hardDisk))
if a[7] != "lg1" { c.usesExperimentalXS24 = true; c.hasDepthPlanes = a[7] == "xs24z" }
let m = try IndigoMachine(configuration: c)
m.ethernetController.link = UserModeNetwork(forwards: [], bootSource: nil) { _ in }
m.audioSystem.followsHostClock = paced
let lock = NSLock(); var text = ""
m.consoleSerialChannel.transmittedByteHandler = { b in lock.lock(); text.append(Character(UnicodeScalar(b))); if text.count > 60000 { text.removeFirst(30000) }; lock.unlock() }
try m.powerOn()
let view = IndigoScreenView(machine: m)
var shown = 0, last: UInt64 = 0, longest = 0.0
RunLoop.main.add(Timer(timeInterval: 1/30, repeats: true) { _ in
    let t = Date(); view.refreshIfChanged(); longest = max(longest, Date().timeIntervalSince(t))
    if view.lastDrawnGeneration != last { last = view.lastDrawnGeneration; shown += 1 }
}, forMode: .common)
let start = Date(); var slack = 0.0
Thread { while m.run(instructionCount: 1_000_000) {
    guard paced else { continue }
    let ahead = Double(m.processor.executedInstructionCount) / 100e6 - Date().timeIntervalSince(start) - slack
    if ahead > 0.002 { Thread.sleep(forTimeInterval: min(ahead, 0.05)) } else if ahead < -0.5 { slack += ahead } } }.start()
func pause(_ s: Double) { RunLoop.main.run(until: Date(timeIntervalSinceNow: s)) }
/// Guest seconds.
func wait(_ s: Double) { let e = m.processor.executedInstructionCount + UInt64(s * 100e6); while m.processor.executedInstructionCount < e { pause(0.1) } }
func send(_ s: String) { m.consoleSerialChannel.enqueueHostInput(Array((s + "\r").utf8)) }
func key(_ s: String) { for x in s.utf8 { m.keyboard.typeCharacter(x) } }
func seen(_ s: String) -> Bool { lock.lock(); defer { lock.unlock() }; return text.contains(s) }
func mouse(_ x: Int, _ y: Int, _ l: Bool = false, _ mid: Bool = false, _ r: Bool = false) { m.keyboardMouseSerialController.channelB.enqueueMouseMovement(deltaX: x, deltaY: y, left: l, middle: mid, right: r) }
func shot(_ n: String) {
    let g = view.layer?.contents; guard let g else { return }
    let rep = NSBitmapImageRep(cgImage: g as! CGImage); try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: a[4] + "-" + n + ".png"))
}
for _ in 0..<400 where !seen("login:") { wait(1) }
print("login prompt \(seen("login:")) at \(m.processor.executedInstructionCount / 100_000_000) guest s")
wait(20); shot("login"); key("guest\r"); wait(60); shot("desktop")
send(""); wait(3); send("guest"); wait(12); send(""); wait(6)
send("setenv DISPLAY :0; xhost +; xset s off; ls /usr/demos/bin /usr/sbin | egrep 'xwsh|ep|butt'"); wait(6)
struct G: RandomNumberGenerator { var s: UInt64; mutating func next() -> UInt64 { s &+= 0x9e3779b97f4a7c15; var z = s; z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9; z = (z ^ (z >> 27)) &* 0x94d049bb133111eb; return z ^ (z >> 31) } }
var rng = G(s: UInt64(a[8])!)
func r(_ x: ClosedRange<Int>) -> Int { Int.random(in: x, using: &rng) }
let programs = ["/usr/demos/bin/ep -w", "ivview /usr/share/data/models/X29.iv", "ivview /usr/share/data/models/SgiLogo.iv", "SceneViewer /usr/share/data/models/Pear.iv",
    "showmap", "gr_osview", "clock", "dirview /usr/share/data", "colorview", "soundeditor", "apanel", "showcase", "xterm -e ls -lR /usr/lib", "xwsh -e ls -lR /usr/lib",
    "xcalc", "xclock -update 1", "ipanel", "mouse", "xman", "xlogo", "iiv", "soundfiler", "xmag", "bitmap", "sfplay /usr/share/data/sounds/prosonus/instr/castenet.aiff",
    "buttonfly", "xfontsel", "viewres", "toolchest", "jot /etc/services", "windows", "snapshot"]
send("(xwsh -name beat -geometry 30x5-10-10 -e /bin/sh -c \"while :; do date; sleep 1; done\" &) >& /dev/null"); wait(10)
let end = start.addingTimeInterval(Double(a[6])!)
var n = 0, bad = 0, sessions = 0
while Date() < end, m.stopReason == nil, bad < 4 {
    n += 1
    let p = programs[r(0...programs.count - 1)], name = String(p.split(separator: " ")[0].split(separator: "/").last!)
    send("(\(p) &) >& /dev/null"); wait(Double(r(3...14)))
    let s0 = shown, g0 = m.screenImageSource.frameBufferGeneration
    for _ in 0..<r(5...25) {
        switch r(0...9) {
        case 0...3: for _ in 0..<10 { mouse(r(-60...60), r(-60...60)); pause(0.01) }
        case 4, 5: let b = r(0...2); for _ in 0..<12 { mouse(r(-25...25), r(-25...25), b == 0, b == 1, b == 2); pause(0.02) }; mouse(0, 0)
        case 6: mouse(0, 0, true); pause(0.05); mouse(0, 0); pause(0.05); mouse(0, 0, true); pause(0.05); mouse(0, 0)
        case 7: key(["q", "\u{1b}", "hello\r", "ls\r", " ", "\t"][r(0...5)])
        case 8: for k in 0..<30 { mouse(k % 2 == 0 ? 7 : -7, k % 3 - 1) }   // a burst in one go
        default: wait(0.5)
        }
        wait(0.2)
    }
    mouse(0, 0); send("xlsclients | wc -l; echo X\"\"UP\(n)."); var ok = false
    for _ in 0..<80 { wait(0.5); if seen("XUP\(n).") { ok = true; break } }
    wait(2.5)
    let ds = shown - s0, dg = m.screenImageSource.frameBufferGeneration &- g0
    if !ok || dg == 0 || ds == 0 { bad += 1; print("n=\(n) t=\(Int(Date().timeIntervalSince(start))) TROUBLE after \(name): answered=\(ok) drew=\(dg) shown=\(ds) pc=\(String(m.processor.programCounter, radix: 16))"); shot("trouble\(n)") }
    else { bad = 0; print("n=\(n) t=\(Int(Date().timeIntervalSince(start))) \(name) ok drew=\(dg) shown=\(ds) slowest \(Int(longest * 1000)) ms") }
    if r(0...2) == 0 { send("killall \(name) >& /dev/null"); wait(2) }
    if n % 12 == 0 {
        shot("n\(n)")
        // The random clicks may have ended the session or the beating terminal.
        for w in programs { let k = String(w.split(separator: " ")[0].split(separator: "/").last!); if k != "xwsh" { send("killall \(k) >& /dev/null"); wait(0.7) } }
        send("ps -e | grep xwsh > /dev/null || echo NO\"\"BEAT\(n)."); wait(3)
        if seen("NOBEAT\(n).") { sessions += 1; print("restarting the clock terminal"); send("xhost +"); key("guest\r"); wait(25) }
        send("(xwsh -name beat -geometry 30x5-10-10 -e /bin/sh -c \"while :; do date; sleep 1; done\" &) >& /dev/null"); wait(5)
    }
}
shot("end"); send("ps -ef | tail -30"); wait(6)
print("finished n=\(n) trouble=\(bad) stop=\(m.stopReason ?? "none")\n--- console\n" + text.suffix(3000))
if let g = m.expressGraphics { print(g.diagnosticSummary) }
exit(0)
