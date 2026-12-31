import SwiftUI

/// What the "Test" button shows. Mirrors `EndpointReport` in
/// sidecar/src/endpointCheck.ts.
struct EndpointReport: Codable, Equatable {
    var ok: Bool
    var message: String
}

/// A key field for one Keychain item: the stored key, and the text that the
/// user types over it. An empty text never deletes a key (issue #53); `remove`
/// does, because these keys are optional.
@MainActor @Observable
final class KeyEntry {
    private(set) var stored = ""
    var draft = ""
    private(set) var editing = true
    private(set) var failed = false
    /// The item that the field shows; nil while the server has no address, so
    /// there is nothing to store a key for.
    private(set) var key: Keychain.Key?
    private let read: (Keychain.Key) -> String?
    private let write: (Keychain.Key, String) -> Bool

    init(
        _ key: Keychain.Key? = nil,
        read: @escaping (Keychain.Key) -> String? = { Keychain.read($0) },
        write: @escaping (Keychain.Key, String) -> Bool = { Keychain.save($0, $1) }
    ) {
        self.key = key
        self.read = read
        self.write = write
    }

    /// Show another item. Text that was typed for the old one goes.
    func use(_ key: Keychain.Key?) {
        self.key = key
        load()
    }

    func load() {
        stored = key.flatMap(read) ?? ""
        draft = ""
        editing = stored.isEmpty
        failed = false
    }

    func edit() { editing = true }

    /// Store the typed key. False when the Keychain refused it; the text then
    /// stays in the field.
    @discardableResult func save() -> Bool {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else {
            draft = ""
            editing = stored.isEmpty
            return true
        }
        guard let key, write(key, typed) else {
            failed = true
            return false
        }
        load()
        return true
    }

    func remove() {
        guard let key, write(key, "") else {
            failed = true
            return
        }
        load()
    }
}

/// One run of the server test at a time, and its result. A result is for the
/// settings and the keys that it tested, so any change clears it, and a result
/// that comes after a change is dropped.
@MainActor @Observable
final class EndpointTester {
    struct Subject: Equatable {
        var settings: AdvisorConfig
        var endpointKey: String
        var exaKey: String
    }

    private(set) var testing = false
    private(set) var report: EndpointReport?

    func changed() { report = nil }

    func run(_ subject: () -> Subject, test: (AdvisorConfig) async -> EndpointReport) async {
        guard !testing else { return }
        let tested = subject()
        report = nil
        testing = true
        let result = await test(tested.settings)
        testing = false
        if tested == subject() { report = result }
    }
}

/// The server test of Preferences: sidecar/dist/endpointTest.js in a process
/// of its own, so it uses the code that a session uses. The keys go in the
/// environment, and the settings on stdin.
enum EndpointTest {
    static func run(_ config: AdvisorConfig, readKey: (Keychain.Key) -> String? = { Keychain.read($0) }) async -> EndpointReport {
        let p = Process()
        NodeLaunch.prepare(
            p, script: "dist/endpointTest.js", environment: ProcessInfo.processInfo.environment,
            keys: ProviderKeys.environment(for: config, readKey: readKey))
        let settings: [String: Any] = [
            "url": config.endpointUrl.trimmingCharacters(in: .whitespacesAndNewlines),
            "model": config.endpointModel.trimmingCharacters(in: .whitespacesAndNewlines),
            "webSearch": config.webSearch,
        ]
        guard let input = try? JSONSerialization.data(withJSONObject: settings) else { return report(from: Data()) }
        return report(from: await output(of: p, input: input))
    }

    /// The report in the process's output; a failure when there is none.
    static func report(from output: Data) -> EndpointReport {
        (try? JSONDecoder().decode(EndpointReport.self, from: output))
            ?? EndpointReport(ok: false, message: "The test did not run. See the log.")
    }

    private static func output(of p: Process, input: Data) async -> Data {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                let (stdin, stdout, stderr) = (Pipe(), Pipe(), Pipe())
                p.standardInput = stdin
                p.standardOutput = stdout
                p.standardError = stderr
                stderr.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty { handle.readabilityHandler = nil } else { appLog.appendSidecar(data) }
                }
                do {
                    try p.run()
                    try stdin.fileHandleForWriting.write(contentsOf: input)
                    try stdin.fileHandleForWriting.close()
                    done.resume(returning: stdout.fileHandleForReading.readDataToEndOfFile())
                } catch {
                    appLog.write("endpoint test failed to run: \(error)")
                    done.resume(returning: Data())
                }
            }
        }
    }
}

/// The settings of the "OpenAI-compatible" provider (issue #177): the server,
/// the model, the two optional keys, web search and the test.
struct EndpointSettingsView: View {
    @Binding var url: String
    @Binding var model: String
    @Binding var webSearch: Bool
    /// config.json cannot be used; the keys are in the Keychain and stay
    /// editable.
    var locked = false
    var test: (AdvisorConfig) async -> EndpointReport = { await EndpointTest.run($0) }
    @State var endpointKey = KeyEntry()
    @State var exaKey = KeyEntry(.exa)
    @State var tester = EndpointTester()

    private var settings: AdvisorConfig {
        var c = AdvisorConfig()
        c.provider = AgentProvider.openAICompatible
        (c.endpointUrl, c.endpointModel, c.webSearch) = (url, model, webSearch)
        return c
    }

    private var subject: EndpointTester.Subject {
        .init(settings: settings, endpointKey: endpointKey.stored, exaKey: exaKey.stored)
    }

    /// The Keychain item for the server at `url`.
    private var serverKey: Keychain.Key? { EndpointOrigin.of(url).map { .endpoint(origin: $0) } }

    var body: some View {
        Group {
            TextField("Server URL", text: $url, prompt: Text(verbatim: "http://localhost:8080/v1"))
                .autocorrectionDisabled()
                .disabled(locked)
            TextField("Model", text: $model, prompt: Text("The name that the server uses"))
                .autocorrectionDisabled()
                .disabled(locked)
            KeyField(title: "API key (optional)", entry: endpointKey)
            caption("The key is for this server address only. Another address needs its own key.")
            Toggle("Web search", isOn: $webSearch)
                .disabled(locked)
            caption("On: a card can search the web through Exa. The search text goes to Exa, and can say what the conversation is about.")
            if webSearch {
                KeyField(title: "Exa API key (optional)", entry: exaKey)
                caption("Without a key, Exa allows fewer searches.")
            }
            HStack {
                Button("Test") { Task { await runTest() } }
                    .disabled(tester.testing || url.isEmpty || model.isEmpty)
                if tester.testing { ProgressView().controlSize(.small) }
                if let report = tester.report {
                    Label(report.message, systemImage: report.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(report.ok ? Color.green : Color.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            caption("The transcript text goes to this server. The model gets no connectors and does not read your Claude configuration. It can read the folders in Files. Keys are stored in your macOS Keychain, never in config.json.")
        }
        .onAppear {
            endpointKey.use(serverKey)
            exaKey.load()
        }
        .onChange(of: serverKey) { _, new in endpointKey.use(new) }
        .onChange(of: subject) { tester.changed() }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }

    private func runTest() async {
        // A session uses the stored keys, so the test does too.
        guard endpointKey.save(), exaKey.save() else { return }
        await tester.run({ subject }, test: test)
    }
}

private struct KeyField: View {
    let title: String
    @Bindable var entry: KeyEntry

    var body: some View {
        LabeledContent(title) {
            HStack {
                if entry.editing {
                    SecureField(
                        title, text: $entry.draft,
                        prompt: Text(entry.key == nil ? "Enter the server URL first" : "Paste a key"))
                        .labelsHidden()
                        .disabled(entry.key == nil)
                        .onSubmit { entry.save() }
                    Button("Save") { entry.save() }
                        .disabled(entry.draft.isEmpty)
                } else {
                    Text(Keychain.redacted(entry.stored)).foregroundStyle(.secondary)
                    Button("Change") { entry.edit() }
                    Button("Remove") { entry.remove() }
                }
            }
        }
        if entry.failed {
            Text("The Keychain refused the change.").font(.caption).foregroundStyle(.red)
        }
    }
}
