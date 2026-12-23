// MachineState.swift — the values that make up a machine at one moment.
//
// Every device has one function, transferState, that names its stored
// properties one after the other. The same function saves and loads, so the
// two cannot differ. MachineStateTests compares the names with the properties
// each class really has: a new property has to be named there or here.

import Foundation

public final class MachineState {
    public let isLoading: Bool
    private(set) var entries: [String: Data]
    private var groups = [String]()
    private var loadedKeys = Set<String>()
    /// The first thing that went wrong.
    private(set) var problem: String?
    /// What the person at the Mac should know after loading.
    var notes = [String]()

    /// Starts empty, to be saved into.
    init() { isLoading = false; entries = [:] }
    init(loading entries: [String: Data]) { isLoading = true; self.entries = entries }

    private func path(_ key: String) -> String { (groups + [key]).joined(separator: ".") }

    func group(_ name: String, _ body: () -> Void) {
        groups.append(name)
        body()
        groups.removeLast()
    }

    /// Whether a group is there to be loaded.
    func contains(group name: String) -> Bool {
        let start = path(name) + "."
        return entries.keys.contains { $0.hasPrefix(start) }
    }

    /// Entries that nothing asked for, but for those of a group.
    func unusedKeys(exceptIn group: String) -> [String] {
        entries.keys.filter { !loadedKeys.contains($0) && !$0.hasPrefix(group + ".") }.sorted()
    }

    func fail(_ text: String) { problem = problem ?? text }

    private func transfer(_ key: String, save: () throws -> Data, load: (Data) throws -> Bool) {
        let path = path(key)
        do {
            guard isLoading else {
                precondition(entries[path] == nil, "\(path) is named twice")
                entries[path] = try save()
                return
            }
            guard let data = entries[path] else { return fail("\(path) is missing") }
            loadedKeys.insert(path)
            if try !load(data) { fail("\(path) has the wrong size") }
        } catch { fail("\(path): \(error)") }
    }

    // MARK: Values

    func callAsFunction<Value: Codable>(_ key: String, _ value: inout Value) {
        transfer(key, save: {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            return try encoder.encode([value])
        }, load: { data in
            guard let loaded = try PropertyListDecoder().decode([Value].self, from: data).first else { return false }
            value = loaded
            return true
        })
    }

    func callAsFunction<Value: FixedWidthInteger & Codable>(_ key: String, _ value: inout Value) {
        var values = [value]
        self(key, &values)
        if isLoading, values.count == 1 { value = values[0] }
    }

    /// None is an empty array.
    func callAsFunction<Value: FixedWidthInteger & Codable>(_ key: String, _ value: inout Value?) {
        var values = value.map { [$0] } ?? []
        self(key, &values)
        if isLoading { value = values.first }
    }

    func callAsFunction<Value: FixedWidthInteger & Codable>(_ key: String, _ values: inout [Value]) {
        transfer(key, save: { values.withUnsafeBytes { Data($0) } }, load: { data in
            let size = MemoryLayout<Value>.stride
            guard data.count % size == 0 else { return false }
            values = [Value](unsafeUninitializedCapacity: data.count / size) { buffer, count in
                count = data.copyBytes(to: buffer) / size
            }
            return true
        })
    }

    func callAsFunction<Value: FixedWidthInteger & Codable>(_ key: String, _ rows: inout [[Value]]) {
        var counts = rows.map(\.count), values = rows.flatMap { $0 }
        self(key, &counts)
        self(key + "Values", &values)
        guard isLoading else { return }
        guard counts.allSatisfy({ $0 >= 0 }), counts.reduce(0, +) == values.count else { return fail("\(path(key)) has the wrong size") }
        var start = 0
        rows = counts.map { count in defer { start += count }; return Array(values[start..<start + count]) }
    }

    func memory<Value: FixedWidthInteger>(_ key: String, _ pointer: UnsafeMutablePointer<Value>, count: Int) {
        let buffer = UnsafeMutableBufferPointer(start: pointer, count: count)
        transfer(key, save: { Data(buffer: buffer) }, load: { data in
            guard data.count == count * MemoryLayout<Value>.stride else { return false }
            _ = data.copyBytes(to: buffer)
            return true
        })
    }
}
