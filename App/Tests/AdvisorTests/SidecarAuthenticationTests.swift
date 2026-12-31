import Foundation
import Testing
@testable import Advisor

@MainActor
private final class AuthHarness {
    let store = TranscriptStore()
    var config = AdvisorConfig()
    var keys: [Keychain.Key: String] = [:]
    var children: [Process] = []
    var outputWriters: [FileHandle] = []
    var environment: [String: String] = [:]
    let directory: URL
    var useDevShell = false
    /// What the fake sidecar runs; the default reads stdin until it closes.
    var childScript = AuthHarness.childScript
    /// The number of launches that throw before one runs, as a spawn that
    /// fails does (issue #162). A failed launch adds no child.
    var failingLaunches = 0

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("advisor-auth-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    lazy var manager = SidecarManager(
        store: store,
        loadConfig: { [unowned self] in self.config },
        readKey: { [unowned self] in self.keys[$0] },
        launchProcess: { [unowned self] process in
            if self.failingLaunches > 0 {
                self.failingLaunches -= 1
                throw CocoaError(.fileNoSuchFile)
            }
            // Real harmless subprocess: retain production pipes, environment
            // and termination callbacks without Node, providers or Keychain.
            if !self.useDevShell {
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", self.childScript]
            }
            var environment = process.environment ?? [:]
            environment["ADVISOR_TEST_ENV"] = self.envFile(self.children.count).path
            environment["ADVISOR_TEST_INPUT"] = self.inputFile(self.children.count).path
            process.environment = environment
            let outputPipe = process.standardOutput as! Pipe
            let output = FileHandle(
                fileDescriptor: dup(outputPipe.fileHandleForWriting.fileDescriptor), closeOnDealloc: true)
            try process.run()
            self.children.append(process)
            self.outputWriters.append(output)
        },
        environment: environment,
        exitGrace: exitGrace,
        restartDelay: { [unowned self] _ in self.restartDelay },
        now: { [unowned self] in self.now },
        writeQueue: writeQueue
    )
    /// The manager's stdin writes. A test holds it to keep a frame in the
    /// queue until after a crash (issue #150).
    let writeQueue = DispatchQueue(label: "advisor.test.write")
    /// Fast in tests: the crash path's logic is under test, not its timing.
    var restartDelay: TimeInterval = 0.01
    /// The manager's time. A test moves it, so the healthy-run window does not
    /// depend on how fast the runner is (issue #149).
    var now = Date()

    func messageTypes(_ child: Int) -> [String] {
        messages(child).compactMap { $0["type"] as? String }
    }
    /// The production default; a test of the backstop's timing sets it short
    /// before first touching `manager`.
    var exitGrace: TimeInterval = 2

    static let childScript = """
        printf '%s\\n%s\\n' "${ANTHROPIC_API_KEY-unset}" "${OPENAI_API_KEY-unset}" > "$ADVISOR_TEST_ENV"
        while IFS= read -r line; do
            printf '%s\\n' "$line" >> "$ADVISOR_TEST_INPUT"
        done
        """

    func envFile(_ child: Int) -> URL { directory.appendingPathComponent("env-\(child)") }
    func inputFile(_ child: Int) -> URL { directory.appendingPathComponent("input-\(child)") }

    func messages(_ child: Int) -> [[String: Any]] {
        guard let data = try? Data(contentsOf: inputFile(child)) else { return [] }
        return SidecarManager.ndjsonFrames(data).frames.compactMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }
    }

    func close() {
        manager.stop()
        for child in children {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        for output in outputWriters { try? output.close() }
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Polls `predicate` every 5 ms, for 0.5 s by default; `seconds` for a path
/// that spawns several children in a row (the crash loop).
@MainActor
private func waitFor(seconds: Double = 0.5, _ predicate: () -> Bool) async -> Bool {
    for _ in 0..<Int(seconds * 200) {
        if predicate() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return predicate()
}

@MainActor
@Test func req_sidecar_auth_refresh_nextSessionUsesChangedModeKeyAndProvider() throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.manager.start()
    #expect(h.children.count == 1)
    #expect(h.children[0].environment?["ANTHROPIC_API_KEY"] == nil)

    h.config.authMode = "apiKey"
    h.keys[.anthropic] = "placeholder-anthropic-one"
    h.manager.sendSessionStart("api-session")
    try #require(h.children.count == 2)
    #expect(h.children[1].environment?["ANTHROPIC_API_KEY"] == "placeholder-anthropic-one")

    h.keys[.anthropic] = "placeholder-anthropic-two"
    h.manager.sendSessionEnd()
    h.manager.sendSessionStart("replacement-key-session")
    try #require(h.children.count == 3)
    #expect(h.children[2].environment?["ANTHROPIC_API_KEY"] == "placeholder-anthropic-two")

    h.config.provider = "codex"
    h.keys[.openai] = "placeholder-openai"
    h.manager.sendSessionEnd()
    h.manager.sendSessionStart("different-provider-session")
    try #require(h.children.count == 4)
    #expect(h.children[3].environment?["OPENAI_API_KEY"] == "placeholder-openai")
    #expect(h.children[3].environment?["ANTHROPIC_API_KEY"] == nil)
}

/// An OpenAI-compatible server (issue #177) gets its own two keys, in either
/// authentication mode, and no key of another provider. The other providers get
/// neither of its keys.
@MainActor
@Test func req_generic_keys_goOnlyToTheirProvider() throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.environment = ["ADVISOR_ENDPOINT_API_KEY": "inherited", "ADVISOR_ENDPOINT_KEY_ORIGIN": "inherited", "ADVISOR_EXA_API_KEY": "inherited"]
    h.keys = [.anthropic: "a", .openai: "o", .endpoint(origin: "https://a.example"): "e", .exa: "x"]
    h.config.authMode = "apiKey"
    h.manager.start()
    func keys(_ child: Int) -> [String: String] {
        (h.children[child].environment ?? [:]).filter { ProviderKeys.variables.contains($0.key) }
    }
    #expect(keys(0) == ["ANTHROPIC_API_KEY": "a"])

    h.config.provider = AgentProvider.openAICompatible
    h.config.endpointUrl = "https://a.example/v1"
    h.manager.sendSessionStart("server")
    try #require(h.children.count == 2)
    let server = ["ADVISOR_ENDPOINT_API_KEY": "e", "ADVISOR_ENDPOINT_KEY_ORIGIN": "https://a.example"]
    #expect(keys(1) == server)

    h.config.authMode = "subscription"
    h.config.webSearch = true
    h.manager.sendSessionEnd()
    h.manager.sendSessionStart("search")
    try #require(h.children.count == 3)
    #expect(keys(2) == server.merging(["ADVISOR_EXA_API_KEY": "x"]) { a, _ in a })

    // Another server gets no key, until the user enters one for it.
    h.config.endpointUrl = "https://b.example/v1"
    h.manager.sendSessionEnd()
    h.manager.sendSessionStart("other-server")
    try #require(h.children.count == 4)
    #expect(keys(3) == ["ADVISOR_EXA_API_KEY": "x"])
}

@MainActor
@Test func req_sidecar_auth_subscription_removesInheritedAndPreviousProviderOverrides() throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.environment = ["ANTHROPIC_API_KEY": "inherited-anthropic", "OPENAI_API_KEY": "inherited-openai"]
    h.manager.start()
    #expect(h.children[0].environment?["ANTHROPIC_API_KEY"] == nil)
    #expect(h.children[0].environment?["OPENAI_API_KEY"] == nil)

    h.config.authMode = "apiKey"
    h.keys[.anthropic] = "placeholder-key"
    h.manager.sendSessionStart("api-key")
    try #require(h.children.count == 2)
    h.config.authMode = "subscription"
    h.manager.sendSessionStart("subscription")
    try #require(h.children.count == 3)
    #expect(h.children[2].environment?["ANTHROPIC_API_KEY"] == nil)
    #expect(h.children[2].environment?["OPENAI_API_KEY"] == nil)
}

@MainActor
@Test func req_sidecar_auth_stable_preservesProcessAndReplaysConfigBeforeSession() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.manager.start()
    h.manager.sendLanes(3)
    h.manager.sendAuto(false)
    h.manager.sendSessionStart("first")
    h.manager.sendSessionEnd()
    h.manager.sendSessionStart("second")
    #expect(h.children.count == 1)

    h.config.authMode = "apiKey"
    h.keys[.anthropic] = "placeholder-key"
    h.manager.sendSessionStart("refreshed", context: "context")
    try #require(h.children.count == 2)
    #expect(await waitFor { h.messages(1).count == 3 })
    let frames = h.messages(1)
    try #require(frames.count == 3)
    #expect(frames.map { $0["type"] as? String } == ["config", "config", "session_start"])
    #expect(frames[0]["lanes"] as? Int == 3)
    #expect(frames[1]["auto"] as? Bool == false)
    #expect(frames[2]["sessionId"] as? String == "refreshed")
    #expect(frames[2]["context"] as? String == "context")
    #expect(!(try String(contentsOf: h.inputFile(1), encoding: .utf8)).contains("placeholder-key"))
    h.manager.sendSessionEnd()
    h.manager.sendSessionStart("same-key")
    #expect(h.children.count == 2)
}

@MainActor
@Test func req_sidecar_auth_generation_ignoresReplacedProcessCallbacksAndPendingRetries() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.manager.start()
    let old = h.children[0]
    let oldTermination = try #require(old.terminationHandler)
    let oldOutput = try #require((old.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler)
    h.config.authMode = "apiKey"
    h.keys[.anthropic] = "placeholder-key"
    h.manager.sendSessionStart("replacement")
    try #require(h.children.count == 2)
    #expect(await waitFor { !old.isRunning })

    var states: [String] = []
    let request = try #require(h.manager.askDocument(question: "question", document: "doc") {
        _, state in states.append(state)
    })
    let stalePipe = Pipe()
    try stalePipe.fileHandleForWriting.write(contentsOf: Data(
        "{\"type\":\"card\",\"id\":\"stale\"}\n".utf8))
    oldOutput(stalePipe.fileHandleForReading)
    oldTermination(old)
    await Task.yield()
    #expect(states.isEmpty)
    #expect(h.store.cards.isEmpty)
    #expect(h.manager.askDocument(question: "still connected", document: "doc") { _, _ in } != nil)
    try h.outputWriters[1].write(contentsOf: Data(
        "{\"type\":\"document_answer\",\"id\":\"\(request)\",\"body\":\"answer\",\"state\":\"done\"}\n".utf8))
    #expect(await waitFor { states == ["done"] })

    // A genuine crash schedules backoff. Starting the next session replaces it
    // immediately, so that already-scheduled retry must become a no-op.
    h.children[1].terminate()
    #expect(await waitFor { h.store.status.contains("restarting") })
    h.manager.sendSessionStart("during-backoff")
    try #require(h.children.count == 3)
    try await Task.sleep(for: .milliseconds(1150))
    #expect(h.children.count == 3)
}

@MainActor
@Test func sidecarAuthenticationSurvivesDevLoginProfileOverrides() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.useDevShell = true
    h.environment = ["ZDOTDIR": h.directory.path, "PATH": "/usr/bin:/bin"]
    let profile = """
        export PATH="\(h.directory.path):/usr/bin:/bin"
        export ANTHROPIC_API_KEY=profile-anthropic
        export OPENAI_API_KEY=profile-openai
        """
    try profile.write(to: h.directory.appendingPathComponent(".zprofile"), atomically: true, encoding: .utf8)
    let node = h.directory.appendingPathComponent("node")
    try ("#!/bin/sh\n" + AuthHarness.childScript).write(to: node, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: node.path)
    h.manager.start()
    #expect(await waitFor { FileManager.default.fileExists(atPath: h.envFile(0).path) })
    #expect(try String(contentsOf: h.envFile(0), encoding: .utf8) == "unset\nunset\n")

    h.config.authMode = "apiKey"
    h.keys[.anthropic] = "selected-placeholder"
    h.manager.sendSessionStart("selected")
    try #require(h.children.count == 2)
    #expect(await waitFor { FileManager.default.fileExists(atPath: h.envFile(1).path) })
    #expect(try String(contentsOf: h.envFile(1), encoding: .utf8) == "selected-placeholder\nunset\n")
    #expect(!h.children[1].arguments!.joined().contains("selected-placeholder"))
}

// The shutdown contract: the app closes the sidecar's stdin and the sidecar
// exits on its own, through Node's exit handlers (where the Agent SDK kills the
// CLI processes it spawned). SIGTERM skips those, so it is only the backstop.

@MainActor
@Test func req_sidecar_shutdown_closesStdinAndLetsTheSidecarExitCleanly() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.manager.start()
    let child = h.children[0]
    h.manager.stop()
    try #require(await waitFor { !child.isRunning }) // reading the reason of a live process raises
    // It left on stdin close, not by signal.
    #expect(child.terminationReason == .exit)
    #expect(child.terminationStatus == 0)
}

@MainActor
@Test func req_sidecar_shutdown_terminatesASidecarThatIgnoresStdinClose() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.childScript = "exec sleep 30" // never reads stdin
    // A loaded CI runner can resume this test late after stop(). The first
    // check needs a margin of more than 1 s before the SIGTERM (issue #121).
    h.exitGrace = 2
    h.manager.start()
    let child = h.children[0]
    h.manager.stop()
    try await Task.sleep(for: .milliseconds(50))
    #expect(child.isRunning, "no signal before the grace period")
    try await Task.sleep(for: .seconds(h.exitGrace))
    try #require(await waitFor { !child.isRunning })
    #expect(child.terminationReason == .uncaughtSignal)
}

// ⌘Q exits the app synchronously after finishQuit, so the delayed backstop
// could never fire there: the quit path waits, bounded, for the clean exit.

@MainActor
@Test func req_sidecar_shutdown_quitWaitsForTheCleanExit() throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.manager.start()
    let child = h.children[0]
    let t0 = Date()
    h.manager.stopForExit()
    let elapsed = Date().timeIntervalSince(t0)
    try #require(!child.isRunning)
    #expect(child.terminationReason == .exit)
    #expect(elapsed < 1, "left on stdin close, well inside the wait")
}

@MainActor
@Test func req_sidecar_shutdown_quitTerminatesASidecarThatIgnoresStdinClose() throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.childScript = "exec sleep 30"
    h.manager.start()
    let child = h.children[0]
    h.manager.stopForExit(waitingUpTo: 0.2)
    #expect(child.isRunning || child.terminationReason == .uncaughtSignal) // terminate() is asynchronous
    child.waitUntilExit()
    #expect(child.terminationReason == .uncaughtSignal)
}

/// A question asked before Listen keeps its card into the session (issue #104).
/// Listen on the same login lets the sidecar finish it; Listen after a login
/// change replaces the sidecar, which can never finish it, so it fails rather
/// than spinning.
@MainActor
@Test func req_sidecar_auth_refresh_failsCardsTheReplacedSidecarWasAnswering() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.manager.start()
    h.store.cards = [Card(id: "c1", created: Date(), kind: "query", title: "Q", body: "…", state: "streaming")]

    h.manager.sendSessionStart("same-login")
    #expect(h.children.count == 1)
    #expect(h.store.cards[0].state == "streaming", "the running sidecar finishes it")

    h.config.authMode = "apiKey"
    h.keys[.anthropic] = "placeholder-anthropic"
    h.manager.sendSessionEnd()
    let note = EditorialNote(id: UUID(), time: Date(), text: "Bob is the CFO")
    h.manager.sendSessionStart("changed-login", notes: [note])
    try #require(h.children.count == 2)
    #expect(h.store.cards[0].state == "failed")
    // The replacement is told the notes typed before Listen, after the start
    // that clears its transcript.
    #expect(await waitFor { h.messageTypes(1).last == "note" })
    #expect(h.messageTypes(1).suffix(2) == ["session_start", "note"], "\(h.messageTypes(1))")
}

// Crash recovery (DESIGN.md: SidecarManager), pinned at the manager level —
// before, only Card.apply and the backoff-replaced-by-a-new-session case were
// covered (code review 2026-10-17).

@MainActor
@Test func req_sidecar_crash_failsInFlightCardsAndReplaysTheSessionOnRestart() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.manager.start()
    h.manager.sendLanes(2)
    h.manager.sendAuto(true)
    h.manager.sendSessionStart("s1", context: "the context")
    h.store.cards = [Card(id: "c1", created: Date(), kind: "answer", title: "t", body: "…", state: "streaming")]
    // The frames above are written on a queue. A crash before they arrive
    // makes a write fail, and that status replaced "restarting" before the
    // poll saw it (found with issue #149).
    #expect(await waitFor(seconds: 5) { h.messageTypes(0).last == "session_start" })
    h.children[0].terminate() // a crash, from the manager's point of view
    // Generous windows, as for the crash loop below: noticing the exit and
    // respawning took over 0.5 s on a loaded CI runner.
    #expect(await waitFor(seconds: 5) { h.store.status.contains("restarting (1/5)") })
    #expect(h.store.cards[0].state == "failed", "a card the dead sidecar can never finish")
    #expect(await waitFor(seconds: 5) { h.children.count == 2 })
    // The replacement is told what the running conversation depends on, in order.
    #expect(await waitFor(seconds: 5) { h.messageTypes(1).contains("session_start") })
    #expect(h.messageTypes(1) == ["config", "config", "session_start"], "\(h.messageTypes(1))")
    let start = h.messages(1).last { $0["type"] as? String == "session_start" }
    #expect(start?["sessionId"] as? String == "s1")
    #expect(start?["context"] as? String == "the context")
}

/// Output that the app read before a crash can reach the main actor after the
/// termination handler. It must not open a card, or make a failed card
/// research again: no sidecar would ever end it (SidecarSupervisor.qnt,
/// USE_PROCESS_CHECK).
@MainActor
@Test func req_sidecar_crash_outputThatComesAfterTheCrashIsDropped() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.restartDelay = 600 // no restart in this test
    h.manager.start()
    h.manager.sendSessionStart("s1")
    h.store.cards = [Card(id: "c1", created: Date(), kind: "answer", title: "t", body: "…", state: "streaming")]
    let child = h.children[0]
    let output = try #require((child.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler)
    func send(_ frames: String) throws {
        let pipe = Pipe()
        try pipe.fileHandleForWriting.write(contentsOf: Data(frames.utf8))
        output(pipe.fileHandleForReading)
    }
    // The handler works before the crash.
    try send("{\"type\":\"card\",\"id\":\"c2\",\"kind\":\"answer\"}\n")
    #expect(await waitFor(seconds: 5) { h.store.cards.count == 2 })

    child.terminate()
    #expect(await waitFor(seconds: 5) { h.store.status.contains("restarting") })
    try send("""
        {"type":"card_update","id":"c1","body":"more","state":"streaming"}
        {"type":"card","id":"c3","kind":"answer"}

        """)
    try await Task.sleep(for: .milliseconds(100))
    #expect(h.store.cards.count == 2)
    #expect(h.store.cards.allSatisfy { $0.state == "failed" })
}

/// A frame still in the write queue at a crash is written to the dead sidecar
/// and fails. That failure must not replace the restart status (issue #150).
@MainActor
@Test func req_sidecar_crash_aWriteThatFailsAfterTheCrashKeepsTheRestartStatus() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.restartDelay = 30 // no restart in the test: the window after the crash stays open
    h.manager.start()
    // Hold the write queue, so the frame below is written after the crash.
    let gate = DispatchSemaphore(value: 0)
    h.writeQueue.async { gate.wait() }
    h.manager.sendLanes(2)
    h.children[0].terminate() // a crash, from the manager's point of view
    #expect(await waitFor(seconds: 5) { h.store.status.contains("restarting (1/5)") })
    gate.signal()
    // The write ran and queued its report for the main actor; let it run.
    await withCheckedContinuation { done in h.writeQueue.async { done.resume() } }
    try await Task.sleep(for: .milliseconds(100))
    #expect(h.store.status.contains("restarting (1/5)"), "\(h.store.status)")
}

/// A line spoken after a crash finds no sidecar and is dropped. The crash
/// status says that already, and it must stay (found with issue #150).
@MainActor
@Test func req_sidecar_crash_aMessageDroppedInTheRestartWindowKeepsTheRestartStatus() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.restartDelay = 30 // no restart in the test: the window after the crash stays open
    h.manager.start()
    h.children[0].terminate()
    try #require(await waitFor(seconds: 5) { h.store.status.contains("restarting (1/5)") })
    let crashStatus = h.store.status
    h.manager.sendUtterance(Utterance(time: Date(), source: .them, text: "still talking", latencyMs: 0))
    #expect(h.store.status == crashStatus)
}

/// When the restarts are spent, the status tells the user what to do. A line
/// spoken after that must not hide it (found with issue #150).
@MainActor
@Test func req_sidecar_crash_aMessageDroppedAfterTheLastRestartKeepsTheInstruction() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.childScript = "exit 7" // dies at once, every time
    h.manager.start()
    try #require(await waitFor(seconds: 5) { h.store.status.contains("restart attempts exhausted") })
    h.manager.sendUtterance(Utterance(time: Date(), source: .them, text: "still talking", latencyMs: 0))
    h.manager.sendUtterance(Utterance(time: Date(), source: .them, text: "and again", latencyMs: 0))
    #expect(h.store.status == "sidecar crashed (7) — restart attempts exhausted; press Stop, then Resume")
}

/// With no crash status, a dropped message sets the status as before: before
/// the first start, and after a stop, which ends the crash state.
@MainActor
@Test func req_sidecar_crash_aMessageDroppedWithNoCrashShowsTheOldStatus() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.manager.sendUtterance(Utterance(time: Date(), source: .them, text: "before any start", latencyMs: 0))
    #expect(h.store.status == "sidecar not running — message dropped")
    h.childScript = "exit 7"
    h.manager.start()
    try #require(await waitFor(seconds: 5) { h.store.status.contains("restart attempts exhausted") })
    h.manager.stop()
    h.manager.sendUtterance(Utterance(time: Date(), source: .them, text: "after a stop", latencyMs: 0))
    #expect(h.store.status == "sidecar not running — message dropped")
}

// A request sent while no sidecar runs (issue #161). Before, it was lost with
// no sign: the Ask box cleared, and the status line hid "message dropped", or
// after a crash, `send` set no status. Now it shows as a failed card with the
// reason, as a request that a crash loses does, and the crash status stays.

/// The failed card for a request that no sidecar took.
private let notRunning = "failed: sidecar not running"

@MainActor
@Test func req_lost_requests_fail_queryAfterACrash() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.restartDelay = 30 // no restart in the test: no sidecar runs after the crash
    h.manager.start()
    h.children[0].terminate()
    try #require(await waitFor(seconds: 5) { h.store.status.contains("restarting (1/5)") })
    let crashStatus = h.store.status

    #expect(h.manager.sendQuery("What is Cedar?") == nil, "not sent")

    #expect(!h.manager.isAwaitingCards, "no card can come for it")
    #expect(h.store.cards.count == 1, "\(h.store.cards)")
    let failed = try #require(h.store.cards.first)
    #expect(failed.kind == "query")
    #expect(failed.title == "What is Cedar?")
    #expect(failed.state == "failed")
    #expect(failed.body == notRunning)
    #expect(h.store.status == crashStatus)
}

@MainActor
@Test func req_lost_requests_fail_actionAfterTheLastRestart() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.childScript = "exit 7" // dies at once, every time
    h.manager.start()
    try #require(await waitFor(seconds: 5) { h.store.status.contains("restart attempts exhausted") })
    let line = Utterance(
        time: Date(timeIntervalSinceNow: -60), source: .them, text: "It takes 100 a second.", latencyMs: 0)
    h.store.utterances = [line]

    #expect(h.manager.sendAction("factcheck", text: "100 a second", triggerId: line.id.uuidString) == nil)

    #expect(!h.manager.isAwaitingCards)
    #expect(h.store.cards.count == 1, "\(h.store.cards)")
    let failed = try #require(h.store.cards.first)
    #expect(failed.kind == "factcheck")
    #expect(failed.title == "100 a second")
    #expect(failed.triggerId == line.id.uuidString)
    #expect(failed.created == line.time, "the card shows under its line")
    #expect(failed.state == "failed")
    #expect(failed.body == notRunning)
    #expect(h.store.status == "sidecar crashed (7) — restart attempts exhausted; press Stop, then Resume")
}

@MainActor
@Test func req_lost_requests_fail_summaryAfterACrash() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.restartDelay = 30 // no restart in the test: no sidecar runs after the crash
    h.manager.start()
    h.children[0].terminate()
    try #require(await waitFor(seconds: 5) { h.store.status.contains("restarting (1/5)") })

    #expect(!h.manager.sendSummariseLive(cardId: nil, transcript: "them: Cedar is the billing rewrite."))

    #expect(!h.manager.isAwaitingSummary, "Summarise is free again")
    #expect(h.store.cards.count == 1, "\(h.store.cards)")
    let failed = try #require(h.store.cards.first)
    #expect(failed.kind == "summary")
    #expect(failed.title == "Summary")
    #expect(failed.state == "failed")
    #expect(failed.body == notRunning)
}

/// A re-summarise updates the summary card in place, so it opens no card. The
/// summary stays, with a line that says why it was not updated, as for a
/// re-summarise that the sidecar fails.
@MainActor
@Test func req_lost_requests_fail_resummariseAfterACrash() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.restartDelay = 30 // no restart in the test: no sidecar runs after the crash
    h.manager.start()
    h.children[0].terminate()
    try #require(await waitFor(seconds: 5) { h.store.status.contains("restarting (1/5)") })
    var summary = Card(id: "c1", created: Date(), kind: "summary", title: "Summary", body: "…", state: "pending")
    summary.apply(body: "The call settled on Cedar.", state: "done")
    h.store.cards = [summary]

    #expect(!h.manager.sendSummariseLive(cardId: "c1", transcript: "them: Cedar is the billing rewrite."))

    #expect(h.store.cards.count == 1, "\(h.store.cards)")
    let card = try #require(h.store.cards.first)
    #expect(card.state == "failed")
    #expect(card.body == "The call settled on Cedar.\n\n*Couldn't update the summary: sidecar not running*")
}

/// The other side of issue #150: while the sidecar runs, a write failure is
/// the only sign of the fault, so it shows.
@MainActor
@Test func req_sidecar_crash_aWriteFailureWhileTheSidecarRunsShows() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    // The child closes its stdin, says so, and stays: a write to it fails.
    h.childScript = #"exec 0<&-; : > "$ADVISOR_TEST_ENV"; exec sleep 30"#
    h.manager.start()
    try #require(await waitFor(seconds: 5) { FileManager.default.fileExists(atPath: h.envFile(0).path) })
    h.manager.sendLanes(2)
    #expect(await waitFor(seconds: 5) { h.store.status.contains("sidecar write failed") }, "\(h.store.status)")
    #expect(h.children[0].isRunning)
}

@MainActor
@Test func req_sidecar_crash_exhaustsTheRestartBudgetInACrashLoop() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.childScript = "exit 7" // dies at once, every time
    h.manager.start()
    // Six spawns, six terminations and five backoffs: generous on a loaded runner.
    #expect(await waitFor(seconds: 5) { h.store.status.contains("restart attempts exhausted") })
    #expect(h.children.count == 6, "the first spawn plus five restarts: \(h.children.count)")
    #expect(h.store.status.contains("sidecar crashed (7)"))
    #expect(h.store.status.contains("press Stop, then Resume"))
}

/// When the restarts are spent, the status asks the user to stop and start
/// listening again. Resume does what it asks: a new sidecar starts, gets the
/// session again, and has a fresh restart budget (issue #160).
@MainActor
@Test func req_sidecar_crash_resumeAfterTheLastRestartStartsTheSidecarAgain() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.manager.start()
    h.manager.sendLanes(2)
    h.manager.sendAuto(true)
    h.manager.sendSessionStart("s1", context: "the context")
    #expect(await waitFor(seconds: 5) { h.messageTypes(0).last == "session_start" })
    h.childScript = "exit 7" // each restart dies at once
    h.children[0].terminate()
    try #require(await waitFor(seconds: 5) { h.store.status.contains("restart attempts exhausted") })
    let resumed = h.children.count
    h.childScript = AuthHarness.childScript

    h.manager.restartIfDown()

    try #require(h.children.count == resumed + 1)
    #expect(await waitFor(seconds: 5) { h.messageTypes(resumed).contains("session_start") })
    #expect(h.messageTypes(resumed) == ["config", "config", "session_start"], "\(h.messageTypes(resumed))")
    let start = h.messages(resumed).last { $0["type"] as? String == "session_start" }
    #expect(start?["sessionId"] as? String == "s1")
    #expect(start?["context"] as? String == "the context")
    // A fresh budget: the next crash is restart 1 again, not "exhausted".
    h.children[resumed].terminate()
    #expect(await waitFor(seconds: 5) { h.store.status.contains("restarting (1/5)") }, "\(h.store.status)")
}

/// Resume starts a sidecar only for a live session whose sidecar is down: not
/// while one runs, and not before a session or after a stop (issue #160).
@MainActor
@Test func req_sidecar_crash_resumeStartsNoSidecarWhenOneRunsOrNoSessionIsLive() throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.manager.restartIfDown()
    #expect(h.children.isEmpty, "no session yet")
    h.manager.start()
    h.manager.sendSessionStart("s1")
    h.manager.restartIfDown()
    #expect(h.children.count == 1, "a sidecar runs")
    h.manager.stop()
    h.manager.restartIfDown()
    #expect(h.children.count == 1, "the stop ended the session")
}

@MainActor
@Test func req_sidecar_crash_aHealthyRunResetsTheBudget() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    // Crashes within the window count towards the budget; one after it resets
    // the budget. The test moves the manager's time itself: with the real
    // time and a short window, a slow runner put the second crash after the
    // window, and the budget reset too early (issue #149). The waits are for
    // real child processes, so they are generous on a loaded runner.
    h.manager.start()
    h.children[0].terminate()
    #expect(await waitFor(seconds: 5) { h.children.count == 2 })
    h.children[1].terminate()
    #expect(await waitFor(seconds: 5) { h.store.status.contains("restarting (2/5)") })
    #expect(await waitFor(seconds: 5) { h.children.count == 3 })
    h.now += 61 // a healthy run: longer than the 60 s window
    h.children[2].terminate()
    #expect(await waitFor(seconds: 5) { h.store.status.contains("restarting (1/5)") })
}

// Notes after a restart (issue #162, `#notes-after-restart`). A restarted
// sidecar gets the notes that the session shows, after `session_start`,
// because the user typed them on purpose. Utterances are not sent again
// (DESIGN.md: SidecarManager).

/// The ids of the notes that child `child` received, in order.
@MainActor
private func noteIds(_ h: AuthHarness, _ child: Int) -> [String] {
    h.messages(child).filter { $0["type"] as? String == "note" }.compactMap { $0["id"] as? String }
}

/// The spawn at Listen fails once. The restart sends the notes typed before
/// Listen after `session_start`, so the agents read them.
@MainActor
@Test func req_notes_after_restart_aFailedSpawnAtListenSendsTheNotesTypedBefore() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.manager.start()
    h.manager.sendLanes(2)
    // A note typed before Listen, as `TranscriptView.addNote` adds it.
    let note = try #require(h.store.addNote("Bob is the CFO", at: Date()))
    h.manager.sendNote(note)
    // A login change at Listen replaces the sidecar, and that spawn fails.
    h.config.authMode = "apiKey"
    h.keys[.anthropic] = "placeholder-key"
    h.failingLaunches = 1
    h.manager.sendSessionStart("s1", context: "the context", notes: h.store.beginSession())
    #expect(h.children.count == 1, "the spawn at Listen failed")

    #expect(await waitFor(seconds: 5) { h.children.count == 2 })
    #expect(await waitFor(seconds: 5) { h.messageTypes(1).last == "note" }, "\(h.messageTypes(1))")
    #expect(h.messageTypes(1) == ["config", "session_start", "note"], "\(h.messageTypes(1))")
    #expect(noteIds(h, 1) == [note.id.uuidString])
    let sent = h.messages(1).last
    #expect(sent?["text"] as? String == "Bob is the CFO")
    #expect(sent?["ts"] as? Double == note.time.timeIntervalSince1970)
}

/// A crash later in the session: the restarted sidecar gets every note that
/// the first one read, typed before Listen and during the session, in order.
@MainActor
@Test func req_notes_after_restart_aCrashLaterSendsTheSessionNotesAgain() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.manager.start()
    h.manager.sendLanes(2)
    h.manager.sendAuto(true)
    let before = try #require(h.store.addNote("Bob is the CFO", at: Date()))
    h.manager.sendNote(before)
    h.manager.sendSessionStart("s1", context: "the context", notes: h.store.beginSession())
    let during = try #require(h.store.addNote("the migration is the Q1 one", at: Date()))
    h.manager.sendNote(during)
    let both = [before.id.uuidString, during.id.uuidString]
    #expect(await waitFor(seconds: 5) { noteIds(h, 0).suffix(2) == both[...] })

    h.children[0].terminate() // a crash, from the manager's point of view

    #expect(await waitFor(seconds: 5) { h.children.count == 2 })
    #expect(await waitFor(seconds: 5) { h.messageTypes(1).count == 5 }, "\(h.messageTypes(1))")
    #expect(h.messageTypes(1) == ["config", "config", "session_start", "note", "note"], "\(h.messageTypes(1))")
    #expect(noteIds(h, 1) == both)
}

/// A note added while no sidecar runs is dropped by the send, but the next
/// sidecar gets it. A note that the user deleted is not sent again: the user
/// took it out of the session.
@MainActor
@Test func req_notes_after_restart_aNoteAddedWhileDownIsSentButADeletedNoteIsNot() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.restartDelay = 30 // no backoff restart in the test: Resume starts the sidecar
    h.manager.start()
    let kept = try #require(h.store.addNote("Bob is the CFO", at: Date()))
    let deleted = try #require(h.store.addNote("Alice is the CFO", at: Date()))
    h.manager.sendSessionStart("s1", notes: h.store.beginSession())
    #expect(await waitFor(seconds: 5) { noteIds(h, 0).count == 2 })
    h.children[0].terminate()
    try #require(await waitFor(seconds: 5) { h.store.status.contains("restarting (1/5)") })

    let whileDown = try #require(h.store.addNote("the migration is the Q1 one", at: Date()))
    h.manager.sendNote(whileDown)
    h.store.dismissNote(deleted.id)
    h.manager.restartIfDown()

    try #require(h.children.count == 2)
    #expect(await waitFor(seconds: 5) { noteIds(h, 1).count == 2 }, "\(h.messageTypes(1))")
    #expect(h.messageTypes(1) == ["session_start", "note", "note"], "\(h.messageTypes(1))")
    #expect(noteIds(h, 1) == [kept.id.uuidString, whileDown.id.uuidString])
}

/// After the session ends, a restart starts no session, so it sends no notes,
/// although the window shows them until it closes.
@MainActor
@Test func req_notes_after_restart_noneAfterTheSessionEnds() async throws {
    let h = try AuthHarness()
    defer { h.close() }
    h.manager.start()
    h.manager.sendLanes(2)
    _ = try #require(h.store.addNote("Bob is the CFO", at: Date()))
    h.manager.sendSessionStart("s1", notes: h.store.beginSession())
    h.manager.sendSessionEnd()
    #expect(await waitFor(seconds: 5) { h.messageTypes(0).last == "session_end" })

    h.children[0].terminate()

    #expect(await waitFor(seconds: 5) { h.children.count == 2 })
    #expect(await waitFor(seconds: 5) { h.messageTypes(1) == ["config"] }, "\(h.messageTypes(1))")
    // Give a wrong frame the time to arrive.
    try await Task.sleep(for: .milliseconds(200))
    #expect(h.messageTypes(1) == ["config"], "\(h.messageTypes(1))")
}
