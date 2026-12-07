import CoreFoundation
import Foundation

// Test support: reads the traces that `quint run --mbt --out-itf` writes, in
// the Informal Trace Format (ITF), for the trace-replay tests
// (`*TraceTests.swift`). `quint/generate-traces.sh` writes the traces into
// `App/Tests/Traces/<Spec>/`. See quint/README.md.

/// A trace value that does not have the expected ITF shape.
struct ItfError: Error, CustomStringConvertible {
    let description: String

    init(expected what: String, got value: Any?) {
        let text = value.flatMap { v in
            (try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed]))
                .flatMap { String(data: $0, encoding: .utf8) }
        } ?? String(describing: value)
        description = "ITF: expected \(what), got \(text)"
    }

    init(_ description: String) {
        self.description = description
    }
}

/// Decoders for ITF values.
enum Itf {
    /// `{"#bigint": "7"}`
    static func int(_ value: Any?) throws -> Int {
        guard let text = (value as? [String: Any])?["#bigint"] as? String, let n = Int(text) else {
            throw ItfError(expected: "an int", got: value)
        }
        return n
    }

    /// A JSON boolean. `JSONSerialization` gives an `NSNumber`, so the type
    /// is checked: a number is not a bool.
    static func bool(_ value: Any?) throws -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw ItfError(expected: "a bool", got: value)
        }
        return number.boolValue
    }

    static func string(_ value: Any?) throws -> String {
        guard let text = value as? String else { throw ItfError(expected: "a string", got: value) }
        return text
    }

    static func list(_ value: Any?) throws -> [Any] {
        guard let items = value as? [Any] else { throw ItfError(expected: "a list", got: value) }
        return items
    }

    /// `{"#set": [...]}`
    static func set(_ value: Any?) throws -> [Any] {
        guard let items = (value as? [String: Any])?["#set"] as? [Any] else {
            throw ItfError(expected: "a set", got: value)
        }
        return items
    }

    /// `{"#map": [[key, value], ...]}`
    static func map(_ value: Any?) throws -> [(key: Any, value: Any)] {
        guard let entries = (value as? [String: Any])?["#map"] as? [Any] else {
            throw ItfError(expected: "a map", got: value)
        }
        return try entries.map { entry in
            guard let pair = entry as? [Any], pair.count == 2 else {
                throw ItfError(expected: "a map entry", got: entry)
            }
            return (key: pair[0], value: pair[1])
        }
    }

    /// A record field.
    static func field(_ value: Any?, _ name: String) throws -> Any {
        guard let record = value as? [String: Any], let field = record[name] else {
            throw ItfError(expected: "a record with \(name)", got: value)
        }
        return field
    }

    /// `{"tag": "Full", "value": ...}`
    static func variant(_ value: Any?) throws -> (tag: String, value: Any?) {
        guard let object = value as? [String: Any], let tag = object["tag"] as? String else {
            throw ItfError(expected: "a variant", got: value)
        }
        return (tag, object["value"])
    }

    /// A value of the spec type `None | Some(int)`.
    static func optionalInt(_ value: Any?) throws -> Int? {
        let (tag, payload) = try variant(value)
        switch tag {
        case "None": return nil
        case "Some": return try int(payload)
        default: throw ItfError(expected: "None or Some", got: value)
        }
    }
}

/// One state of a trace.
struct ItfState {
    let index: Int
    private let json: [String: Any]

    init(index: Int, json: [String: Any]) {
        self.index = index
        self.json = json
    }

    /// Random traces carry action metadata. Scenarios record the call as a
    /// variant with a `Call` suffix and its arguments as record fields.
    var action: String {
        if let name = json["mbt::actionTaken"] as? String { return name }
        guard let call = try? Itf.variant(variable("lastCall")), call.tag.hasSuffix("Call") else { return "?" }
        if call.tag == "NoCall" { return "init" }
        return call.tag.prefix(1).lowercased() + call.tag.dropFirst().dropLast("Call".count)
    }

    /// The value of a spec variable, by its name without the module path.
    func variable(_ name: String) throws -> Any {
        guard let key = json.keys.first(where: { $0 == name || $0.hasSuffix("::\(name)") }) else {
            throw ItfError("state \(index): no variable \(name)")
        }
        return json[key] as Any
    }

    /// The input from a random pick or from a scenario's recorded call.
    func pick(_ name: String) throws -> Any {
        guard let picks = json["mbt::nondetPicks"] as? [String: Any] else {
            return try Itf.field(Itf.variant(variable("lastCall")).value, name)
        }
        let (tag, value) = try Itf.variant(picks[name])
        guard tag == "Some", let value else { throw ItfError("state \(index): no pick for \(name)") }
        return value
    }

    /// These models sample success on every choice except 1. A deterministic
    /// scenario records the actual Boolean argument instead of a draw.
    func pickedSuccess() throws -> Bool {
        if json["mbt::nondetPicks"] == nil { return try Itf.bool(pick("ok")) }
        return try Itf.int(pick("okRoll")) > 1
    }
}

/// The traces of one spec, in `App/Tests/Traces/<Spec>/`.
struct ItfTraces {
    let folder: URL

    init(spec: String) {
        if let root = ProcessInfo.processInfo.environment["QUINT_TRACES"], !root.isEmpty {
            folder = URL(fileURLWithPath: root, isDirectory: true)
                .appendingPathComponent("app").appendingPathComponent(spec)
        } else {
            folder = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()  // AdvisorTests
                .deletingLastPathComponent()  // Tests
                .appendingPathComponent("Traces")
                .appendingPathComponent(spec)
        }
    }

    /// The message of a test that finds no traces. Git ignores the traces, so
    /// a new checkout has none until the script writes them.
    var noTraces: String {
        "no traces in \(folder.path): run `bash quint/generate-traces.sh` first"
    }

    /// The trace files, named `trace_0.itf.json`, `trace_1.itf.json` and so
    /// on, in number order. Empty when the folder has no traces.
    var files: [String] {
        var names: [String] = []
        while FileManager.default.fileExists(atPath: url(of: "trace_\(names.count).itf.json").path) {
            names.append("trace_\(names.count).itf.json")
        }
        return names
    }

    /// The states of the trace file `name`.
    func states(of name: String) throws -> [ItfState] {
        let data = try Data(contentsOf: url(of: name))
        let root = try JSONSerialization.jsonObject(with: data)
        guard let states = (root as? [String: Any])?["states"] as? [[String: Any]] else {
            throw ItfError("\(name): no states")
        }
        return states.enumerated().map { ItfState(index: $0.offset, json: $0.element) }
    }

    /// Mark a trace after its replay. The wrapper checks receipts only after
    /// the test runner passes, including any nonthrowing `#expect` checks.
    func recordReplay(of name: String) throws {
        let environment = ProcessInfo.processInfo.environment
        guard let receipts = environment["QUINT_RECEIPTS"] else { return }
        guard let rootPath = environment["QUINT_REPLAY_ROOT"] else { throw ItfError("missing replay manifest folder") }
        let root = URL(fileURLWithPath: rootPath, isDirectory: true).resolvingSymlinksInPath().path
        let file = url(of: name).resolvingSymlinksInPath().path
        guard file.hasPrefix(root + "/") else {
            throw ItfError("\(file): trace is outside the replay manifest folder")
        }
        let receipt = URL(fileURLWithPath: receipts, isDirectory: true)
            .appendingPathComponent(String(file.dropFirst(root.count + 1)))
        try FileManager.default.createDirectory(at: receipt.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: receipt, options: .atomic)
    }

    private func url(of name: String) -> URL {
        folder.appendingPathComponent(name)
    }
}

/// The value of the stored property `name` of `subject`, which can be private.
func storedProperty<T>(_ name: String, of subject: Any, as _: T.Type = T.self) throws -> T {
    guard let child = Mirror(reflecting: subject).children.first(where: { $0.label == name }) else {
        throw ItfError("\(type(of: subject)) has no stored property \(name)")
    }
    guard let value = child.value as? T else {
        throw ItfError("\(type(of: subject)).\(name) is a \(type(of: child.value)), not a \(T.self)")
    }
    return value
}
