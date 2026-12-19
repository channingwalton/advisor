import Foundation
import Testing

@testable import Advisor

// Replays the traces of quint/SidecarSupervisor.qnt on the real
// SidecarManager, with a real child process for each sidecar. `HeldTasks`
// holds each callback and timer until the spec's step for it. The child
// (`sleep`) never reads its stdin and never ends by itself: the test reads
// the frames that the manager sent, and ends the process when the spec does.
// After each step, the test compares the manager's state, the cards in the
// store, the processes, and the callbacks that wait, with the spec.
// `quint/generate-traces.sh` writes the traces (see quint/README.md).

private let traces = ItfTraces(spec: "SidecarSupervisor")

@Test func theSidecarSupervisorTracesExist() {
    #expect(!traces.files.isEmpty, "\(traces.noTraces)")
}

private typealias Step = @MainActor () -> Void

/// The manager's callbacks and timers, held until the test runs them.
private final class HeldTasks: SidecarTasks, @unchecked Sendable {
    private let lock = NSLock()
    private var reports: [Step] = []
    private var timers: [(delay: TimeInterval, step: Step)] = []

    func report(_ step: @escaping Step) {
        lock.withLock { reports.append(step) }
    }

    @MainActor
    func run(after delay: TimeInterval, _ step: @escaping Step) {
        lock.withLock { timers.append((delay, step)) }
    }

    /// The callbacks that started since the last call, in their order.
    func takeReports() -> [Step] {
        lock.withLock {
            defer { reports = [] }
            return reports
        }
    }

    /// The timers of `delay` that started since the last call.
    func takeTimers(of delay: TimeInterval) -> [Step] {
        lock.withLock {
            defer { timers.removeAll { $0.delay == delay } }
            return timers.filter { $0.delay == delay }.map(\.step)
        }
    }
}

/// A sidecar process. The test calls the manager's handlers itself.
@MainActor
private final class Child {
    /// The longest wait for the end of a process. It is short after the first
    /// failure, so that one fault does not cost 10 s in each trace.
    private static var patience = Duration.seconds(10)

    let process: Process
    private let onExit: @Sendable (Process) -> Void
    private let onOutput: @Sendable (FileHandle) -> Void
    /// The read end of the child's stdin.
    private let input: FileHandle
    private var unread = Data()
    private(set) var stdinClosed = false
    /// The last session frame was a `session_start`.
    private(set) var knowsSession = false

    init(launching process: Process) throws {
        self.process = process
        let stdin = try #require(process.standardInput as? Pipe).fileHandleForReading
        let stdout = try #require(process.standardOutput as? Pipe).fileHandleForReading
        onExit = try #require(process.terminationHandler)
        onOutput = try #require(stdout.readabilityHandler)
        process.terminationHandler = nil
        input = FileHandle(
            fileDescriptor: fcntl(stdin.fileDescriptor, F_DUPFD_CLOEXEC, 0), closeOnDealloc: true)
        _ = fcntl(input.fileDescriptor, F_SETFL, O_NONBLOCK)
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["300"]
        try process.run()
    }

    /// Read the frames that the manager sent.
    func readInput() {
        guard process.isRunning else { return }
        var bytes = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(input.fileDescriptor, &bytes, bytes.count)
            if count == 0 { stdinClosed = true }
            guard count > 0 else { break }
            unread.append(contentsOf: bytes[..<count])
        }
        let (frames, rest) = SidecarManager.ndjsonFrames(unread)
        unread = rest
        for frame in frames {
            let message = try? JSONSerialization.jsonObject(with: frame) as? [String: Any]
            switch message?["type"] as? String {
            case "session_start": knowsSession = true
            case "session_end": knowsSession = false
            default: break
            }
        }
    }

    /// The sidecar sends `frame`.
    func send(_ frame: [String: Any]) throws {
        let pipe = Pipe()
        let data = try JSONSerialization.data(withJSONObject: frame) + Data([0x0A])
        try pipe.fileHandleForWriting.write(contentsOf: data)
        onOutput(pipe.fileHandleForReading)
    }

    func kill() { _ = Darwin.kill(process.processIdentifier, SIGKILL) }

    /// Wait for the end of the process, then call the termination handler.
    func end() async throws {
        let deadline = ContinuousClock.now + Self.patience
        while process.isRunning {
            guard ContinuousClock.now < deadline else {
                Self.patience = .milliseconds(100)
                throw ItfError("the sidecar process still runs")
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        try input.close()
        onExit(process)
    }
}

/// A request or a card, with the generation of its sidecar.
private struct Tagged: Hashable {
    let gen: Int
    let id: Int

    init(_ value: Any?) throws {
        gen = try Itf.int(Itf.field(value, "gen"))
        id = try Itf.int(Itf.field(value, "id"))
    }
}

@MainActor
private final class Replay {
    private static let exitGrace: TimeInterval = 2
    private static let restartDelay: TimeInterval = 1
    private static let healthyRun: TimeInterval = 60
    private static let launchTime = Date(timeIntervalSince1970: 1_000_000)

    private let tasks = HeldTasks()
    private let writeQueue = DispatchQueue(label: "advisor.test.sidecar-trace.write")
    private var now = Replay.launchTime
    private var config = AdvisorConfig()
    private var launchSucceeds = true
    /// The sidecar processes, by generation.
    private var children: [Int: Child] = [:]
    private var launched: Child?

    private var terminations: [Int: Step] = [:]
    private var spawnFailures: [Int: Step] = [:]
    private var backoffs: [Int: Step] = [:]
    private var exitTimers: [Int: Step] = [:]
    private var writeFailures: [Tagged: Step] = [:]

    /// The app's id of each request that was sent, by its id in the spec.
    private var requests: [Int: String] = [:]
    private var seenCards: Set<String> = []

    private lazy var services = AppServices(makeSidecar: { [unowned self] store in
        SidecarManager(
            store: store,
            loadConfig: { [unowned self] in config },
            readKey: { _ in "placeholder" },
            launchProcess: { [unowned self] process in
                guard launchSucceeds else { throw CocoaError(.fileNoSuchFile) }
                launched = try Child(launching: process)
            },
            environment: [:],
            exitGrace: Self.exitGrace,
            healthyRunSeconds: Self.healthyRun,
            maxRestarts: 2,
            restartDelay: { _ in Self.restartDelay },
            now: { [unowned self] in now },
            writeQueue: writeQueue,
            tasks: tasks)
    })
    private var manager: SidecarManager { services.sidecar }
    private var store: TranscriptStore { services.store }

    func take(_ state: ItfState, after before: ItfState, _ clue: Comment) async throws {
        func run<Key>(_ held: inout [Key: Step], _ key: Key) throws {
            let waiting = held.removeValue(forKey: key)
            let step = try #require(waiting, clue)
            step()
        }
        func gen(_ pick: String) throws -> Int { try Itf.int(state.pick(pick)) }

        launchSucceeds = try state.pickedSuccess()
        switch state.action {
        case "start": manager.start()
        case "sendSessionStart": manager.sendSessionStart("session")
        case "sendSessionEnd": manager.sendSessionEnd()
        case "closeRecording":
            // What `AppServices.finishClose` does with the sidecar and the cards.
            manager.closeRecording()
            for card in store.cards where card.isResearching { manager.sendCancel(card.runId) }
            store.cards = []
        case "abandonAwaitedCards": services.stopAgents()
        case "stop": manager.stop()
        case "sendQuery":
            let id = try Itf.int(Itf.field(before.variable("a"), "nextRequest"))
            requests[id] = manager.sendQuery("\(id)")
        case "sendMessage": manager.sendSessionContext("context")
        case "cardFrame":
            let request = try Tagged(state.pick("req"))
            let id = try #require(requests[request.id], clue)
            try receive(["type": "card", "id": "card-\(request.id)", "request": id], from: request.gen, clue)
        case "autoCardFrame":
            let id = try Itf.int(Itf.field(before.variable("a"), "nextAuto"))
            let current = try Itf.int(Itf.field(before.variable("m"), "generation"))
            try receive(["type": "card", "id": "card-\(id)", "kind": "answer"], from: current, clue)
        case "cardEnds":
            let card = try Tagged(state.pick("ended"))
            try receive(
                ["type": "card_update", "id": "card-\(card.id)", "body": "answer", "state": "done"],
                from: card.gen, clue)
        case "restartIfDown": manager.restartIfDown()
        case "changeAuth": config.authMode = config.authMode == "apiKey" ? "subscription" : "apiKey"
        case "processExits", "processLeaves":
            let g = try gen(state.action == "processExits" ? "exiting" : "leaving")
            let child = try #require(children[g], clue)
            child.kill()
            try await end(child, g, clue)
        case "processIgnoresClose": break  // The child never reads its stdin.
        case "onTermination":
            // Each launch is at `launchTime`.
            now += try Itf.bool(state.pick("healthy")) ? Self.healthyRun + 1 : Self.healthyRun
            try run(&terminations, gen("terminated"))
            now = Self.launchTime
        case "onSpawnFailure": try run(&spawnFailures, gen("failedSpawn"))
        case "onBackoff": try run(&backoffs, gen("backoff"))
        case "onExitTimer":
            let g = try gen("exitTimer")
            let child = try #require(children[g], clue)
            let terminates = child.process.isRunning
            try run(&exitTimers, g)
            if terminates { try await end(child, g, clue) }
        case "onWriteFailure": try run(&writeFailures, Tagged(state.pick("failedWrite")))
        default: Issue.record("\(clue.rawValue): unknown action")
        }
        try collect(state, after: before, clue)
    }

    private func receive(_ frame: [String: Any], from gen: Int, _ clue: Comment) throws {
        let child = try #require(children[gen], clue)
        try child.send(frame)
        let reports = tasks.takeReports()
        try #require(reports.count == 1, clue)
        reports[0]()
    }

    private func end(_ child: Child, _ gen: Int, _ clue: Comment) async throws {
        try await child.end()
        let reports = tasks.takeReports()
        try #require(reports.count == 1, clue)
        terminations[gen] = reports[0]
    }

    /// Take the process, the callbacks and the timers that the step started.
    /// They must be the ones that the spec's step started.
    private func collect(_ state: ItfState, after before: ItfState, _ clue: Comment) throws {
        func added<T: Hashable>(_ name: String, _ decode: (Any?) throws -> T) throws -> Set<T> {
            func all(_ s: ItfState) throws -> Set<T> {
                Set(try Itf.set(Itf.field(s.variable("e"), name)).map { try decode($0) })
            }
            return try all(state).subtracting(all(before))
        }
        func hold<Key: Hashable>(_ name: String, _ started: [Step], _ keys: [Key], in held: inout [Key: Step]) throws {
            try #require(started.count == keys.count, "\(clue.rawValue): \(name) that started")
            for (key, step) in zip(keys, started) { held[key] = step }
        }

        if let child = launched {
            children[try storedProperty("generation", of: manager)] = child
            launched = nil
        }
        writeQueue.sync {}
        children.values.forEach { $0.readInput() }

        // No step starts both a spawn failure and a write failure.
        let reports = tasks.takeReports()
        let failedSpawns = try added("spawnFailures", Itf.int)
        let failedWrites = try added("writeFailures", Tagged.init).sorted { $0.id < $1.id }
        try #require(failedSpawns.isEmpty || failedWrites.isEmpty, clue)
        if failedSpawns.isEmpty {
            try hold("write failures", reports, failedWrites, in: &writeFailures)
        } else {
            try hold("spawn failures", reports, Array(failedSpawns), in: &spawnFailures)
        }
        try hold(
            "backoff timers", tasks.takeTimers(of: Self.restartDelay), Array(added("backoffs", Itf.int)),
            in: &backoffs)
        try hold(
            "exit timers", tasks.takeTimers(of: Self.exitGrace), Array(added("exitTimers", Itf.int)),
            in: &exitTimers)
    }

    /// Throws at the first difference: after it, the later steps mean nothing.
    func expectAgrees(_ state: ItfState, after before: ItfState?, _ clue: Comment) throws {
        func agree<T: Equatable>(_ name: String, _ real: T, _ spec: T) throws {
            try #require(real == spec, "\(clue.rawValue): \(name)")
        }
        let (m, e, a) = (try state.variable("m"), try state.variable("e"), try state.variable("a"))

        let generation: Int = try storedProperty("generation", of: manager)
        try agree("generation", generation, Itf.int(Itf.field(m, "generation")))
        let process: Process? = try storedProperty("process", of: manager)
        let current = try Itf.optionalInt(Itf.field(m, "process"))
        try agree("process", process.map(ObjectIdentifier.init), current.flatMap { children[$0] }.map { ObjectIdentifier($0.process) })
        try agree("restartAttempts", storedProperty("restartAttempts", of: manager), Itf.int(Itf.field(m, "restartAttempts")))
        for name in ["downAfterFailure", "acceptsAutomaticCards"] {
            try agree(name, storedProperty(name, of: manager), Itf.bool(Itf.field(m, name)))
        }
        let session: String? = try storedProperty("lastSessionId", of: manager)
        try agree("lastSessionId", session != nil, Itf.bool(Itf.field(m, "lastSessionId")))
        try agree("awaitedCards", awaited(), Itf.list(Itf.field(m, "awaitedCards")).map(Itf.int))
        if let current {
            let auth: [String: String]? = try storedProperty("spawnedAuth", of: manager)
            let key = try Itf.int(Itf.field(m, "spawnedAuth")) == 1 ? "placeholder" : nil
            try agree("spawnedAuth", auth, key.map { ["ANTHROPIC_API_KEY": $0] } ?? [:])
            try agree("the key of the child", children[current]?.process.environment?["ANTHROPIC_API_KEY"], key)
        }

        let status = try Itf.variant(Itf.field(m, "status")).tag
        try agree("status", statusKind(), status)
        if status == "CrashStatus", try Itf.bool(Itf.field(a, "crashHeld")) {
            try agree(
                "the status says to press Stop, then Resume", store.status.contains("press Stop, then Resume"),
                Itf.bool(Itf.field(a, "restartsSpent")))
        }

        let researching = store.cards.filter(\.isResearching).map(\.id)
        try agree(
            "researching", Set(researching),
            Set(Itf.set(Itf.field(m, "researching")).map { "card-\(try Itf.int($0))" }))
        try agree("the new cards", newCards(), try before.map { try Self.newCards(state, after: $0) } ?? [])

        let alive = Set(try Itf.set(Itf.field(e, "alive")).map(Itf.int))
        try agree("alive", Set(children.filter { $0.value.process.isRunning }.keys), alive)
        let closed = Set(try Itf.set(Itf.field(e, "stdinClosed")).map(Itf.int))
        for g in alive {
            try agree("the stdin of sidecar \(g) is closed", children[g]?.stdinClosed, closed.contains(g))
        }
        if let current, alive.contains(current) {
            try agree("knowsSession", children[current]?.knowsSession, Itf.bool(Itf.field(a, "knowsSession")))
        }
    }

    /// The requests that await their card, by their id in the spec, in send order.
    private func awaited() throws -> [Int] {
        let cards: [String: Any] = try storedProperty("awaitedCards", of: manager)
        let bySequence = try cards.values.map { card -> (Int, String) in
            (try storedProperty("sequence", of: card), try storedProperty("title", of: card))
        }
        return bySequence.sorted { $0.0 < $1.0 }.compactMap { Int($0.1) }
    }

    private func statusKind() -> String {
        let kinds = [
            "idle": "NoStatus", "sidecar crashed": "CrashStatus", "sidecar failed to start": "CrashStatus",
            "sidecar not running": "DroppedStatus", "sidecar write failed": "WriteFailedStatus",
        ]
        return kinds.first { store.status.hasPrefix($0.key) }?.value ?? store.status
    }

    /// The cards that came since the last call, in the order of the store. A
    /// card that the app made for a lost request has the question as its title.
    private func newCards() -> [String] {
        store.cards.filter { seenCards.insert($0.id).inserted }
            .map { $0.id.hasPrefix("card-") ? $0.id : "\($0.state) \($0.title)" }
    }

    private static func newCards(_ state: ItfState, after before: ItfState) throws -> [String] {
        let (a, old) = (try state.variable("a"), try before.variable("a"))
        func shown(_ value: Any) throws -> [Int: Int] {
            Dictionary(uniqueKeysWithValues: try Itf.map(Itf.field(value, "cardsShown")).map {
                (try Itf.int($0.key), try Itf.int($0.value))
            })
        }
        let batches = try Itf.list(Itf.field(a, "failBatches"))
            .dropFirst(Itf.list(Itf.field(old, "failBatches")).count)
            .flatMap { try Itf.list($0).map(Itf.int) }
        let (now, then) = (try shown(a), try shown(old))
        let others = now.keys.filter { now[$0] != then[$0] && !batches.contains($0) }.sorted()
        let statuses = Dictionary(uniqueKeysWithValues: try Itf.map(Itf.field(a, "status")).map {
            (try Itf.int($0.key), try Itf.variant($0.value).tag)
        })
        let auto = try Itf.int(Itf.field(old, "nextAuto"))..<Itf.int(Itf.field(a, "nextAuto"))
        return batches.map { "failed \($0)" }
            + others.map { statuses[$0] == "Answered" ? "card-\($0)" : "failed \($0)" }
            + auto.map { "card-\($0)" }
    }

    /// End every process that still runs.
    func finish() async throws {
        for child in children.values where child.process.isRunning {
            child.kill()
            try await child.end()
        }
    }
}

@MainActor
@Test(.serialized, arguments: traces.files)
func sidecarManagerFollowsTheQuintTrace(_ file: String) async throws {
    let states = try traces.states(of: file)
    let replay = Replay()
    do {
        try replay.expectAgrees(states[0], after: nil, "\(file), state 0")
        for (before, state) in zip(states, states.dropFirst()) {
            let clue = Comment(rawValue: "\(file), state \(state.index), after \(state.action)")
            try await replay.take(state, after: before, clue)
            try replay.expectAgrees(state, after: before, clue)
            // The other tests of the suite need the main actor too.
            await Task.yield()
        }
    } catch {
        try await replay.finish()
        throw error
    }
    try await replay.finish()
    try traces.recordReplay(of: file)
}
