// MachineLibraryWindow.swift — what the app shows when it is opened: the
// machines, their settings and the button that starts one.

import AppKit
import SwiftUI
import XIRI

final class MachineLibraryModel: ObservableObject {
    let library: MachineLibrary
    @Published var machines: [LibraryMachine]
    @Published var selection: String? { didSet { UserDefaults.standard.set(selection, forKey: "selectedMachine") } }
    /// Called with the machine and whether it goes on from its saved state.
    var start: (LibraryMachine, Bool) -> Void = { _, _ in }

    init(library: MachineLibrary = .standard) {
        self.library = library
        machines = library.machines()
        let last = UserDefaults.standard.string(forKey: "selectedMachine")
        selection = machines.contains { $0.id == last } ? last : machines.first?.id
    }

    func tell(_ message: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        alert.runModal()
    }

    func addMachine() {
        var settings = MachineSettings()
        // The next one has another name, and mostly the same PROM.
        settings.promPath = machines.first { !$0.settings.promPath.isEmpty }?.settings.promPath ?? ""
        var number = 1
        while machines.contains(where: { $0.settings.name == settings.name }) { number += 1; settings.name = "Indigo \(number)" }
        do {
            let machine = try library.addMachine(settings)
            machines = library.machines()
            selection = machine.id
        } catch { tell("The machine could not be made.", error.localizedDescription) }
    }

    func removeMachine(_ machine: LibraryMachine) {
        let alert = NSAlert()
        alert.messageText = "Move “\(machine.settings.name)” to the Trash?"
        let ownsDisk = machine.settings.diskPath.hasPrefix(machine.folder.path + "/")
        alert.informativeText = ownsDisk ? "Its hard disk goes with it, and everything on that." : "The files you chose for it, such as its hard disk, stay where they are."
        alert.addButton(withTitle: "Move to Trash").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do { try FileManager.default.trashItem(at: machine.folder, resultingItemURL: nil) } catch {
            return tell("The machine could not be moved to the Trash.", error.localizedDescription)
        }
        machines = library.machines()
        if !machines.contains(where: { $0.id == selection }) { selection = machines.first?.id }
    }

    func update(_ machine: LibraryMachine) {
        guard let index = machines.firstIndex(where: { $0.id == machine.id }), machines[index] != machine else { return }
        machines[index] = machine
        do { try machine.save() } catch { tell("The settings could not be saved.", error.localizedDescription) }
    }

    func makeDisk(for machine: LibraryMachine, megabytes: Int) {
        var path = machine.newDiskPath, number = 1
        while FileManager.default.fileExists(atPath: path) { number += 1; path = machine.folder.appendingPathComponent("disk \(number).img").path }
        do {
            try HardDiskImage.create(path: path, megabytes: megabytes)
            var changed = machine
            changed.settings.diskPath = path
            update(changed)
        } catch { tell("The hard disk could not be made.", error.localizedDescription) }
    }

    func requestStart(_ machine: LibraryMachine, goesOn: Bool) {
        if let problem = machine.settings.problem(goesOn: goesOn) { return tell("“\(machine.settings.name)” cannot start yet.", problem) }
        if !goesOn, machine.hasSavedState {
            let alert = NSAlert()
            alert.messageText = "Start “\(machine.settings.name)” from the beginning?"
            alert.informativeText = "Its saved state is discarded. IRIX finds its disk as after a power cut and checks it; unsaved work is lost."
            alert.addButton(withTitle: "Start").hasDestructiveAction = true
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            do { try FileManager.default.removeItem(atPath: machine.savedStatePath) } catch {
                return tell("The saved state could not be discarded.", error.localizedDescription)
            }
        }
        var machine = machine
        if !goesOn {
            do { try machine.adaptConsole() } catch { return tell("The machine’s PROM settings could not be changed.", error.localizedDescription) }
        }
        start(machine, goesOn)
    }
}

struct MachineLibraryView: View {
    @ObservedObject var model: MachineLibraryModel

    var body: some View {
        NavigationSplitView {
            List(model.machines, selection: $model.selection) { machine in
                HStack(spacing: 10) {
                    MachinePicture(machine: machine).frame(width: 60, height: 48).clipShape(RoundedRectangle(cornerRadius: 4))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(machine.settings.name).lineLimit(1)
                        Text(machine.hasSavedState ? "Saved" : machine.settings.graphicsBoard == .none ? "No graphics" : machine.settings.graphicsBoard.title).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
                .contextMenu { Button("Move to Trash…") { model.removeMachine(machine) } }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 220)
            .safeAreaInset(edge: .bottom) {
                Button { model.addMachine() } label: { Label("New Machine", systemImage: "plus") }
                    .buttonStyle(.borderless).frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
        } detail: {
            if let machine = model.machines.first(where: { $0.id == model.selection }) {
                MachineDetailView(model: model, machine: Binding(get: { machine }, set: { model.update($0) })).id(machine.id)
            } else {
                WelcomeView(model: model)
            }
        }
        .frame(minWidth: 760, minHeight: 560)
    }
}

private struct WelcomeView: View {
    let model: MachineLibraryModel

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApplication.shared.applicationIconImage).resizable().frame(width: 128, height: 128)
            Text("An Indigo on your Mac").font(.largeTitle.bold())
            Text("You need the boot PROM of an SGI Indigo R4000 (IP20), and either a hard disk image with IRIX or an IRIX 5.3 CD to install it from. XIRI brings none of them.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary).frame(maxWidth: 440)
            Button("New Machine") { model.addMachine() }.controlSize(.large).keyboardShortcut(.defaultAction)
        }.padding(40)
    }
}

private struct MachinePicture: View {
    let machine: LibraryMachine

    var body: some View {
        // A machine without a screen has no picture in its saved state.
        if let image = (machine.hasSavedState ? NSImage(contentsOfFile: machine.savedStatePath + "/screen.png") : nil) ?? NSImage(contentsOfFile: machine.picturePath) {
            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
        } else {
            LinearGradient(colors: [Color(red: 0.36, green: 0.28, blue: 0.62), Color(red: 0.16, green: 0.11, blue: 0.32)], startPoint: .top, endPoint: .bottom)
                .overlay(Image(systemName: "desktopcomputer").foregroundStyle(.white.opacity(0.6)))
        }
    }
}

extension MachineSettings.GraphicsBoard {
    var title: String {
        switch self {
        case .entry: return "Entry graphics"
        case .xs24: return "XS24"
        case .xs24z: return "XS24 with Z-buffer"
        case .none: return "None"
        }
    }
}

private struct MachineDetailView: View {
    let model: MachineLibraryModel
    @Binding var machine: LibraryMachine

    var body: some View {
        let isSaved = machine.hasSavedState
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                MachinePicture(machine: machine).frame(width: 150, height: 120).clipShape(RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 10) {
                    TextField("Name", text: $machine.settings.name).textFieldStyle(.plain).font(.title.bold())
                    HStack {
                        Button(isSaved ? "Continue" : "Start") { model.requestStart(machine, goesOn: isSaved) }
                            .controlSize(.large).keyboardShortcut(.defaultAction)
                        if isSaved { Button("Start from the Beginning…") { model.requestStart(machine, goesOn: false) }.controlSize(.large) }
                    }
                    if isSaved { Text("Goes on where you left it. Its hardware cannot change until then.").font(.callout).foregroundStyle(.secondary) }
                }
                Spacer(minLength: 0)
            }.padding(20)
            Form {
                Section("Hardware") {
                    PathRow(title: "Boot PROM", empty: "None chosen", path: $machine.settings.promPath)
                    PathRow(title: "Hard disk", empty: "None", path: $machine.settings.diskPath, canClear: true) {
                        Menu("New") {
                            ForEach([1, 2, 4], id: \.self) { size in Button("Empty Disk, \(size) GB") { model.makeDisk(for: machine, megabytes: size * 1024) } }
                        }.fixedSize()
                    }
                    Picker("CD-ROM drive", selection: $machine.settings.discDrive) {
                        Text("Not fitted").tag(MachineSettings.Drive.none)
                        Text("Empty").tag(MachineSettings.Drive.empty)
                        Text("With a disc").tag(MachineSettings.Drive.disc)
                    }
                    if machine.settings.discDrive == .disc {
                        PathRow(title: "Disc", empty: "None chosen", path: $machine.settings.discPath, choosesFolders: true)
                    }
                    Toggle("Tape drive", isOn: $machine.settings.hasTapeDrive)
                    if machine.settings.hasTapeDrive {
                        PathRow(title: "Tape", empty: "None; insert one while it runs", path: $machine.settings.tapePath, canClear: true)
                    }
                    Picker("Graphics", selection: $machine.settings.graphicsBoard) {
                        ForEach(MachineSettings.GraphicsBoard.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    if machine.settings.graphicsBoard == .none {
                        Text("Like SGI’s Indigo server: the machine is used through its serial console.").font(.callout).foregroundStyle(.secondary)
                    } else if machine.settings.graphicsBoard != .entry {
                        Text("IRIX must have been installed with an XS24 board fitted.").font(.callout).foregroundStyle(.secondary)
                    }
                    Picker("Memory", selection: $machine.settings.megabytes) {
                        ForEach(MachineSettings.memorySizes, id: \.self) { Text("\($0) MB").tag($0) }
                    }
                }.disabled(isSaved)
                Section("Connections") {
                    Toggle("Network", isOn: $machine.settings.hasNetwork)
                    if machine.settings.hasNetwork {
                        PathRow(title: "Shared folder", empty: "None", path: $machine.settings.sharedFolder, canClear: true, choosesFolders: true, choosesFiles: false)
                    }
                    PathRow(title: "Prints go to", empty: "No printer", path: $machine.settings.printFolder, canClear: true, choosesFolders: true, choosesFiles: false)
                    Toggle("Sound", isOn: $machine.settings.playsSound)
                    Toggle("Mac’s microphone", isOn: $machine.settings.usesMicrophone)
                    Toggle("Share the clipboard", isOn: $machine.settings.sharesClipboard)
                }
            }.formStyle(.grouped)
        }
        .toolbar {
            Button { NSWorkspace.shared.activateFileViewerSelecting([machine.folder]) } label: { Label("Show in Finder", systemImage: "folder") }
            Button { model.removeMachine(machine) } label: { Label("Move to Trash", systemImage: "trash") }
        }
    }
}

private struct PathRow<Extra: View>: View {
    let title: String, empty: String
    @Binding var path: String
    var canClear = false, choosesFolders = false, choosesFiles = true
    @ViewBuilder var extra: Extra

    var body: some View {
        LabeledContent(title) {
            HStack {
                Text(path.isEmpty ? empty : URL(fileURLWithPath: path).lastPathComponent)
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(path.isEmpty ? .secondary : .primary).help(path)
                extra
                if canClear, !path.isEmpty { Button("Clear") { path = "" } }
                Button("Choose…") { choose() }.accessibilityLabel("Choose \(title)")
            }
        }
        .dropDestination(for: URL.self) { files, _ in
            guard let file = files.first, file.isFileURL, file.hasDirectoryPath ? choosesFolders : choosesFiles else { return false }
            path = file.path
            return true
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = choosesFolders
        panel.canChooseFiles = choosesFiles
        panel.canCreateDirectories = !choosesFiles
        panel.message = title
        if !path.isEmpty { panel.directoryURL = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).deletingLastPathComponent() }
        if panel.runModal() == .OK, let file = panel.url { path = file.path }
    }
}

extension PathRow where Extra == EmptyView {
    init(title: String, empty: String, path: Binding<String>, canClear: Bool = false, choosesFolders: Bool = false, choosesFiles: Bool = true) {
        self.init(title: title, empty: empty, path: path, canClear: canClear, choosesFolders: choosesFolders, choosesFiles: choosesFiles) { EmptyView() }
    }
}

enum MachineLibraryWindow {
    /// Shows the library until a machine is to start. Closing the window ends the app.
    static func chooseMachine() -> (machine: LibraryMachine, goesOn: Bool) {
        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
        // Before the first Edit menu: the machine's window has no use for them.
        UserDefaults.standard.register(defaults: ["NSDisabledDictationMenuItem": true, "NSDisabledCharacterPaletteMenuItem": true])
        let model = MachineLibraryModel()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 880, height: 700), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "XIRI"
        window.contentViewController = NSHostingController(rootView: MachineLibraryView(model: model))
        window.setContentSize(NSSize(width: 880, height: 700))
        window.center()
        var choice: (LibraryMachine, Bool)?
        let closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { _ in exit(0) }
        model.start = { machine, goesOn in
            choice = (machine, goesOn)
            application.stop(nil)
            // The loop looks at that only after an event.
            if let event = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
                application.postEvent(event, atStart: true)
            }
        }
        application.mainMenu = menu(model)
        window.makeKeyAndOrderFront(nil)
        application.activate(ignoringOtherApps: true)
        while choice == nil { application.run() }
        NotificationCenter.default.removeObserver(closing)
        window.orderOut(nil)
        return choice!
    }

    private static func menu(_ model: MachineLibraryModel) -> NSMenu {
        let mainMenu = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) {
            let item = NSMenuItem(), menu = NSMenu(title: title)
            for entry in items { menu.addItem(entry) }
            item.submenu = menu
            mainMenu.addItem(item)
        }
        add("XIRI", applicationItems() + [.init(title: "Quit XIRI", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")])
        let edit: [(String, String, String)] = [("Undo", "undo:", "z"), ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"), ("Select All", "selectAll:", "a")]
        add("Edit", edit.map { .init(title: $0.0, action: Selector($0.1), keyEquivalent: $0.2) })
        add("Window", [.init(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"),
                       .init(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")])
        return mainMenu
    }

    static func applicationItems() -> [NSMenuItem] {
        [.init(title: "About XIRI", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""), .separator(),
         .init(title: "Hide XIRI", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"), .separator()]
    }

    /// Another copy of the app, which shows the library: each machine has a process of its own.
    static func open() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-n"] + (ProcessInfo.processInfo.environment["XIRI_LIBRARY"].map { ["--env", "XIRI_LIBRARY=" + $0] } ?? []) + [Bundle.main.bundlePath]
        try? process.run()
        process.waitUntilExit()
    }
}
