// SavedStates.swift — saving the running machine and going back to it.

import Foundation
import XIRI

/// Work for the thread that runs the machine, done between two runs.
enum EmulationThread {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var work = [() -> Void]()

    static func perform(_ body: @escaping () -> Void) { lock.withLock { work.append(body) } }

    static func runWaitingWork() {
        let waiting = lock.withLock { defer { work.removeAll() }; return work }
        for body in waiting { body() }
    }
}

/// What happened to the disks at the last restore, for the window to tell.
nonisolated(unsafe) var restoreNotes = [String]()

/// On the emulation thread. Returns what went wrong, if anything.
@discardableResult func saveMachine(to name: String) -> String? {
    let start = Date(), folder = SavedMachine.folder(named: name)
    var host = SavedMachine.HostConnections()
    host.hasNetwork = hasNetwork
    host.sharedFolder = sharedFolder.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
    host.sharesReadOnly = sharesReadOnly
    host.forwards = networkForwards.map { [$0.hostPort, $0.guestPort] }
    do {
        // Its paging file is made anew at every start, and what was in it is gone.
        if disklessTree != nil { throw SavedMachineError("a machine started with --diskless cannot be saved") }
        try SavedMachine.save(machine, host: host, to: folder) { unfinished in
            if machine.configuration.hasEntryGraphics { _ = ScreenshotWriter.writePortableNetworkGraphic(machine.screenImageSource, to: unfinished + "/screen.png") }
            SerialConsole.shared.save(toFolder: unfinished)
        }
        report(String(format: "saved the machine to %@ in %.1f s", folder, Date().timeIntervalSince(start)))
        return nil
    } catch {
        report("\(error)")
        return "\(error)"
    }
}

/// On the emulation thread. Returns what went wrong, if anything.
@discardableResult func restoreMachine(from name: String) -> String? {
    do {
        if disklessTree != nil { throw SavedMachineError("a machine started with --diskless cannot go back to a saved one") }
        try restore(try SavedMachine(folder: name))
        return nil
    } catch {
        report("\(error)")
        return "\(error)"
    }
}

func restore(_ saved: SavedMachine) throws {
    let notes = try saved.restore(into: machine)
    SerialConsole.shared.restore(fromFolder: saved.folder)
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    for note in notes { report(note) }
    restoreNotes = notes
    report("the machine goes on from \(formatter.string(from: saved.date))")
}

private func report(_ text: String) { FileHandle.standardError.write("xiri: \(text)\r\n".data(using: .utf8)!) }
