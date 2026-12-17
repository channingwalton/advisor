import Foundation
import Testing

@testable import Advisor

// Replays the traces of quint/RecorderLifecycle.qnt on the real Recorder,
// with scripted speech engines, capture sources and microphone permission.
// `HeldTasks` holds each lifecycle operation, callback and retry until the
// spec's step for it, and the scripted parts hold each awaited call, so one
// `runSegment` of the spec is one segment of the real operation. After each
// step, the test compares the recorder's state, and what runs, with the spec.
// A mirror cannot read an atomic field, so `samplesEnabled` is checked with a
// sample, `micRun` by the number of capture starts, and `systemActive` only by
// its effects. `quint/generate-traces.sh` writes the traces (see
// quint/README.md).

private let traces = ItfTraces(spec: "RecorderLifecycle")

@Test func theRecorderLifecycleTracesExist() {
    #expect(!traces.files.isEmpty, "\(traces.noTraces)")
}

private struct ScriptedFailure: Error {}

/// Where the running operation is, and the result of its next call.
@MainActor
private final class Stage {
    enum Position { case running, held, ended }

    var position = Position.running
    /// The result of the next call that can fail.
    var ok = true
    /// No call waits any more: the trace is over.
    private var isOver = false
    private var gate: CheckedContinuation<Void, Never>?

    /// An awaited call waits here until the next segment.
    func hold() async {
        if isOver { return }
        await withCheckedContinuation {
            gate = $0
            position = .held
        }
    }

    func release() {
        position = .running
        gate?.resume()
        gate = nil
    }

    func finish() {
        isOver = true
        release()
    }

    /// Let the recorder's tasks run until `condition` holds.
    func wait(for what: String, until condition: () throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while try !condition() {
            guard ContinuousClock.now < deadline else { throw ItfError("the recorder did not reach: \(what)") }
            await Task.yield()
        }
    }
}

/// The recorder's tasks, held until the test lets each take its step.
@MainActor
private final class HeldTasks: RecorderTasks {
    @MainActor
    final class Operation {
        /// The drain that a stop with no lifecycle work queues. The spec leaves it out.
        var isExtraDrain = false
        private(set) var isOpen = false
        var began = false
        var ended = false
        private var gate: CheckedContinuation<Void, Never>?

        func waitUntilOpen() async {
            if isOpen { return }
            await withCheckedContinuation { gate = $0 }
        }

        func open() {
            isOpen = true
            gate?.resume()
            gate = nil
        }
    }

    private let stage: Stage
    private(set) var operations: [Operation] = []
    private var tail: Task<Void, Never>?
    /// Each operation waits for the one before it.
    private(set) var isSerial = true
    private var reports: [@MainActor () -> Void] = []
    private var retries: [@MainActor () -> Void] = []

    init(stage: Stage) { self.stage = stage }

    /// The operations that the spec's chain holds.
    var chain: [Operation] { operations.filter { !$0.ended && !$0.isExtraDrain } }

    func run(
        after previous: Task<Void, Never>?, _ operation: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        if previous != tail { isSerial = false }
        let held = Operation()
        operations.append(held)
        let task = Task { @MainActor [stage] in
            await previous?.value
            await held.waitUntilOpen()
            held.began = true
            await operation()
            held.ended = true
            if !held.isExtraDrain { stage.position = .ended }
        }
        tail = task
        return task
    }

    nonisolated func report(_ step: @escaping @MainActor () -> Void) {
        MainActor.assumeIsolated { reports.append(step) }
    }

    func retry(after delay: Duration, _ step: @escaping @MainActor () -> Void) {
        retries.append(step)
    }

    /// The callbacks, and the retries, that started since the last call.
    func takeReports() -> [@MainActor () -> Void] {
        defer { reports = [] }
        return reports
    }

    func takeRetries() -> [@MainActor () -> Void] {
        defer { retries = [] }
        return retries
    }

    /// Let every operation end, so that no task waits after the test.
    func finish() async {
        operations.forEach { $0.open() }
        await tail?.value
    }
}

@MainActor
private final class ScriptedEngine: SpeechEngineProtocol {
    nonisolated(unsafe) var onFinal: ((String, Int) -> Void)?
    nonisolated(unsafe) var onVolatile: ((String, Int) -> Void)?
    nonisolated(unsafe) var onUnexpectedEnd: ((Error, Int, Int) -> Void)?

    private let stage: Stage
    private(set) var isRunning = false
    /// The tokens of the last start that succeeded.
    private(set) var runToken = 0
    private var sessionToken = 0
    private(set) var samples = 0

    init(stage: Stage) { self.stage = stage }

    nonisolated func start(sessionToken: Int, runToken: Int) async throws {
        try await begin(sessionToken: sessionToken, runToken: runToken)
    }

    private func begin(sessionToken: Int, runToken: Int) async throws {
        let ok = stage.ok
        isRunning = ok
        if ok { (self.sessionToken, self.runToken) = (sessionToken, runToken) }
        await stage.hold()
        if !ok { throw ScriptedFailure() }
    }

    nonisolated func append(_ samples: [Float]) {
        MainActor.assumeIsolated { self.samples += 1 }
    }

    /// The spec takes the stops of both engines as one step, so a stop does not hold.
    nonisolated func stop() async { await end() }

    private func end() { isRunning = false }

    /// The engine ends by itself.
    func endByItself() {
        isRunning = false
        onUnexpectedEnd?(ScriptedFailure(), sessionToken, runToken)
    }
}

@MainActor
private final class ScriptedMicrophone: MicrophoneCaptureProtocol {
    nonisolated(unsafe) var onSamples: (([Float]) -> Void)?
    nonisolated(unsafe) var onStopped: ((Error?) -> Void)?

    private let stage: Stage
    private(set) var isRunning = false
    private(set) var starts = 0

    init(stage: Stage) { self.stage = stage }

    nonisolated func start(device: InputDevice?, echoCancellation: Bool) throws {
        try MainActor.assumeIsolated {
            starts += 1
            guard stage.ok else { throw ScriptedFailure() }
            isRunning = true
        }
    }

    nonisolated func stop() {
        MainActor.assumeIsolated { isRunning = false }
    }

    func lose() {
        isRunning = false
        onStopped?(nil)
    }
}

@MainActor
private final class ScriptedSystemAudio: SystemAudioCaptureProtocol {
    nonisolated(unsafe) var onSamples: (([Float]) -> Void)?
    nonisolated(unsafe) var onStopped: ((Error?) -> Void)?

    private let stage: Stage
    private(set) var isRunning = false

    init(stage: Stage) { self.stage = stage }

    nonisolated func start() async throws { try await begin() }

    private func begin() async throws {
        let ok = stage.ok
        isRunning = ok
        await stage.hold()
        if !ok { throw ScriptedFailure() }
    }

    nonisolated func stop() async { await end() }

    private func end() async {
        isRunning = false
        await stage.hold()
    }

    func lose() {
        isRunning = false
        onStopped?(nil)
    }
}

private struct SpeechEnd: Hashable {
    let token: Int
    let micSide: Bool

    init(_ value: Any?) throws {
        token = try Itf.int(Itf.field(value, "token"))
        micSide = try Itf.bool(Itf.field(value, "micSide"))
    }
}

private struct Retry: Hashable {
    let source: String
    let epoch: Int
    let attempt: Int

    init(_ value: Any?) throws {
        source = try Itf.variant(Itf.field(value, "source")).tag
        epoch = try Itf.int(Itf.field(value, "epoch"))
        attempt = try Itf.int(Itf.field(value, "attempt"))
    }

    static func all(in state: ItfState) throws -> Set<Retry> {
        Set(try Itf.set(Itf.field(state.variable("env"), "retries")).map(Retry.init))
    }
}

@MainActor
private final class Replay {
    let stage = Stage()
    let tasks: HeldTasks
    let store = TranscriptStore()
    let micEngine: ScriptedEngine
    let sysEngine: ScriptedEngine
    let microphone: ScriptedMicrophone
    let systemAudio: ScriptedSystemAudio
    let recorder: Recorder
    /// While a stop drains, this group has one entry, as for a final that is
    /// not in the store yet.
    private let finals: DispatchGroup
    private var isDraining = false

    private var speechEnds: [SpeechEnd: @MainActor () -> Void] = [:]
    private var micLosses: [Int: @MainActor () -> Void] = [:]
    private var sysLosses: [@MainActor () -> Void] = []
    private var retries: [Retry: @MainActor () -> Void] = [:]

    init() throws {
        tasks = HeldTasks(stage: stage)
        micEngine = ScriptedEngine(stage: stage)
        sysEngine = ScriptedEngine(stage: stage)
        microphone = ScriptedMicrophone(stage: stage)
        systemAudio = ScriptedSystemAudio(stage: stage)
        recorder = try Recorder(
            store: store, micEngine: micEngine, sysEngine: sysEngine,
            capture: microphone, systemCapture: systemAudio,
            requestMicPermission: { [stage] in await Self.answer(stage) },
            requestSystemAccess: { true },
            tasks: tasks)
        finals = try storedProperty("pendingAcceptance", of: recorder)
    }

    private static func answer(_ stage: Stage) async -> Bool {
        let ok = stage.ok
        await stage.hold()
        return ok
    }

    func take(_ state: ItfState, after before: ItfState, _ clue: Comment) async throws {
        switch state.action {
        case "start":
            recorder.start(device: nil, captureSystem: try Itf.bool(state.pick("withSystem")))
        case "stop":
            let queued = tasks.operations.count
            recorder.stop()
            if try hasNoWork(before) {
                try #require(tasks.operations.count == queued + 1, clue)
                tasks.operations[queued].isExtraDrain = true
                tasks.operations[queued].open()
            }
        case "runSegment":
            try await runSegment(state, after: before, clue)
        case "engineEnds":
            let micSide = try Itf.bool(state.pick("micSide"))
            (micSide ? micEngine : sysEngine).endByItself()
            let started = try Itf.set(Itf.field(state.variable("env"), "speechEnds")).map(SpeechEnd.init)
            let ended = try #require(started.first { $0.micSide == micSide && speechEnds[$0] == nil }, clue)
            speechEnds[ended] = try report(clue)
        case "onSpeechEnd":
            let waiting = try speechEnds.removeValue(forKey: SpeechEnd(state.pick("ended")))
            let step = try #require(waiting, clue)
            step()
        case "micLost":
            microphone.lose()
            micLosses[microphone.starts] = try report(clue)
        case "onMicStopped":
            let waiting = try micLosses.removeValue(forKey: Itf.int(state.pick("lostRun")))
            let step = try #require(waiting, clue)
            step()
        case "sysLost":
            systemAudio.lose()
            sysLosses.append(try report(clue))
        case "onSysStopped":
            try #require(!sysLosses.isEmpty, clue)
            let step = sysLosses.removeFirst()
            step()
        case "onRetry":
            let waiting = try retries.removeValue(forKey: Retry(state.pick("retry")))
            let step = try #require(waiting, clue)
            step()
        default:
            Issue.record("\(clue.rawValue): unknown action")
        }
    }

    private func report(_ clue: Comment) throws -> @MainActor () -> Void {
        let reports = tasks.takeReports()
        try #require(reports.count == 1, clue)
        return reports[0]
    }

    /// The first operation goes on to its next wait, or to its end.
    private func runSegment(_ state: ItfState, after before: ItfState, _ clue: Comment) async throws {
        let operation = try #require(tasks.chain.first, clue)
        let head = try #require(Itf.list(before.variable("chain")).first, clue)
        let isStop = try Itf.variant(Itf.field(head, "kind")).tag == "OpStop"
        let next = try Itf.list(state.variable("chain")).first
        // An operation that waits is past its first segment.
        let nextSegment = try next.map { try Itf.int(Itf.field($0, "pc")) } ?? 0
        let drains = isStop && nextSegment == 2

        stage.ok = try state.pickedSuccess()
        if drains {
            finals.enter()
        }
        stage.position = .running
        if isDraining {
            isDraining = false
            finals.leave()
        } else if operation.isOpen {
            stage.release()
        } else {
            operation.open()
        }
        if drains {
            isDraining = true
            // The drain starts in the turn that clears `sinksMayBeActive`.
            try await stage.wait(for: "the drain, \(clue.rawValue)") {
                let sinks: Bool = try storedProperty("sinksMayBeActive", of: recorder)
                return operation.began && !sinks
            }
        } else {
            try await stage.wait(for: "the end of the segment, \(clue.rawValue)") { stage.position != .running }
            try #require(stage.position == (nextSegment == 0 ? .ended : .held), clue)
        }

        let added = try Retry.all(in: state).subtracting(Retry.all(in: before))
        let started = tasks.takeRetries()
        try #require(started.count == added.count && added.count <= 1, clue)
        if let retry = added.first { retries[retry] = started[0] }
    }

    /// `requestStop` finds no lifecycle work.
    private func hasNoWork(_ state: ItfState) throws -> Bool {
        let r = try state.variable("r")
        return try ![
            "desiredRunning", "sinksMayBeActive", "micCaptureActive", "systemActive", "recoveryInFlight", "stopQueued",
        ].contains { try Itf.bool(Itf.field(r, $0)) }
    }

    /// Throws at the first difference: after it, the later steps mean nothing.
    func expectAgrees(_ state: ItfState, _ clue: Comment) throws {
        func agree<T: Equatable>(_ name: String, _ real: T, _ spec: T) throws {
            try #require(real == spec, "\(clue.rawValue): \(name)")
        }
        let (r, env) = (try state.variable("r"), try state.variable("env"))
        for name in ["desiredRunning", "stopQueued", "recoveryInFlight", "sinksMayBeActive", "micCaptureActive"] {
            try agree(name, storedProperty(name, of: recorder), Itf.bool(Itf.field(r, name)))
        }
        for name in ["lifecycleEpoch", "speechRunToken"] {
            try agree(name, storedProperty(name, of: recorder), Itf.int(Itf.field(r, name)))
        }
        for (name, field) in [("micRestarts", "micRestarts"), ("systemRestarts", "sysRestarts")] {
            let budget: RestartBudget = try storedProperty(name, of: recorder)
            let attempts: [Date] = try storedProperty("attempts", of: budget)
            try agree(name, attempts.count, Itf.int(Itf.field(r, field)))
        }
        try agree("listening", store.listening, Itf.bool(Itf.field(r, "listening")))
        try agree("micRun", microphone.starts, Itf.int(Itf.field(r, "micRun")))
        try agree("each operation waits for the one before it", tasks.isSerial, true)
        try agree("the length of the chain", tasks.chain.count, Itf.list(state.variable("chain")).count)

        let samplesEnabled = try Itf.bool(Itf.field(r, "samplesEnabled"))
        let heard = (micEngine.samples, sysEngine.samples)
        microphone.onSamples?([0.25])
        systemAudio.onSamples?([0.25])
        try agree("microphone samples", micEngine.samples > heard.0, samplesEnabled)
        try agree("system samples", sysEngine.samples > heard.1, samplesEnabled)

        try agree("micRunning", microphone.isRunning, Itf.bool(Itf.field(env, "micRunning")))
        try agree("sysRunning", systemAudio.isRunning, Itf.bool(Itf.field(env, "sysRunning")))
        try agree("micEngine", micEngine.isRunning, Itf.bool(Itf.field(env, "micEngine")))
        try agree("sysEngine", sysEngine.isRunning, Itf.bool(Itf.field(env, "sysEngine")))
        try agree("engineToken", micEngine.runToken, Itf.int(Itf.field(env, "engineToken")))
    }

    /// Let every operation end.
    func finish() async {
        if isDraining { finals.leave() }
        stage.finish()
        await tasks.finish()
    }
}

// Serialised: a trace must end within the 60 s window of the restart budget.
@MainActor
@Test(.serialized, arguments: traces.files)
func recorderFollowsTheQuintTrace(_ file: String) async throws {
    let states = try traces.states(of: file)
    let replay = try Replay()
    do {
        try replay.expectAgrees(states[0], "\(file), state 0")
        for (before, state) in zip(states, states.dropFirst()) {
            let clue = Comment(rawValue: "\(file), state \(state.index), after \(state.action)")
            try await replay.take(state, after: before, clue)
            try replay.expectAgrees(state, clue)
        }
    } catch {
        await replay.finish()
        throw error
    }
    await replay.finish()
    try traces.recordReplay(of: file)
}
