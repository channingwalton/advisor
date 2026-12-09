import Foundation
import Testing

@testable import Advisor

// Replays the traces of quint/RecordingClose.qnt on the real AppServices and
// QuitSequence: the end, drain and close tasks, `shutdown` and `finishQuit`,
// with the real SessionWriter and TranscriptStore. The harness plays the rest:
// the recording window (TranscriptView's close paths, with the real
// `SessionClose.action`), a recorder for each window, the agent work (cards
// that research), and the view's debounced write. `SteppedTeardown` holds
// each task of the close and the quit until the spec's step for it, so the
// test takes the spec's steps one at a time. A final save that the spec makes
// fail runs with the session folders (and the recovery folder) read-only.
// After each step, the test compares the services, the writer, the store, the
// tasks and the notes on disk with the spec. `quint/generate-traces.sh`
// writes the traces (see quint/README.md).

private let traces = ItfTraces(spec: "RecordingClose")

@Test func theRecordingCloseTracesExist() {
    #expect(!traces.files.isEmpty, "\(traces.noTraces)")
}

/// Opens once, and stays open with the value that it opened with.
@MainActor
private final class Latch {
    private var value: Bool?
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    func wait() async -> Bool {
        if let value { return value }
        return await withCheckedContinuation { waiters.append($0) }
    }

    func open(_ value: Bool = true) {
        self.value = value
        waiters.forEach { $0.resume(returning: value) }
        waiters = []
    }
}

/// The ports of the close and the quit. Each task waits at a latch until the
/// test lets it take its step. Task ids are given in the order that the tasks
/// start, as the spec gives them.
@MainActor
private final class SteppedTeardown: CloseWaits, QuitWaits {
    enum Kind { case end, drain, close }

    @MainActor
    final class Held {
        let kind: Kind
        let latch = Latch()
        var task: Task<Void, Never>?
        var drain: Task<Bool, Never>?
        /// The step ran (an end or a close task).
        var done = false
        /// A drain's result.
        var result: Bool?

        init(kind: Kind) { self.kind = kind }
    }

    private(set) var held: [Int: Held] = [:]
    private var nextId = 1

    private var quitStart = Latch()
    private var quitBegun = Latch()
    private var quitFinish = Latch()
    private var quitTask: Task<Void, Never>?
    /// What `shutdown` returned for the quit to wait for.
    private(set) var quitTeardown: Task<Void, Never>?

    private func hold(_ kind: Kind) -> Held {
        let held = Held(kind: kind)
        self.held[nextId] = held
        nextId += 1
        return held
    }

    func afterStop(_ stop: Task<Void, Never>?, _ step: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        let held = hold(.end)
        let task = Task { @MainActor in
            await stop?.value
            _ = await held.latch.wait()
            step()
            held.done = true
        }
        held.task = task
        return task
    }

    func drain(_ end: Task<Void, Never>, atMost timeout: Duration) -> Task<Bool, Never> {
        let held = hold(.drain)
        let task = Task { @MainActor in
            let stopped = await held.latch.wait()
            held.result = stopped
            return stopped
        }
        held.drain = task
        return task
    }

    func afterDrain(_ drain: Task<Bool, Never>, _ step: @escaping @MainActor (Bool) -> Void) -> Task<Void, Never> {
        let held = hold(.close)
        let task = Task { @MainActor in
            _ = await held.latch.wait()
            step(await drain.value)
            held.done = true
        }
        held.task = task
        return task
    }

    func quit(
        atMost timeout: Duration,
        begin: @escaping @MainActor () -> Task<Void, Never>?,
        _ step: @escaping @MainActor (Bool) -> Void
    ) -> Task<Void, Never> {
        let (start, begun, finish) = (quitStart, quitBegun, quitFinish)
        let task = Task { @MainActor in
            _ = await start.wait()
            self.quitTeardown = begin()
            begun.open()
            step(await finish.wait())
        }
        quitTask = task
        return task
    }

    /// Let task `id` take its step (a drain gives `result`), and wait for it.
    func resume(_ id: Int, _ result: Bool = true) async throws {
        guard let held = held[id] else { throw ItfError("no task \(id)") }
        held.latch.open(result)
        await held.task?.value
        _ = await held.drain?.value
    }

    /// The quit task's first turn: `shutdown`.
    func beginQuit() async {
        quitStart.open()
        _ = await quitBegun.wait()
    }

    /// The rest of the quit task: `finishQuit`, then the exit.
    func endQuit(finished: Bool) async {
        quitFinish.open(finished)
        await quitTask?.value
    }

    func id(of task: Task<Void, Never>?) -> Int {
        guard let task else { return 0 }
        return held.first { $0.value.task == task }?.key ?? -1
    }

    func id(of drain: Task<Bool, Never>?) -> Int {
        guard let drain else { return 0 }
        return held.first { $0.value.drain == drain }?.key ?? -1
    }
}

/// The recorder of one window. A stop runs until the test completes it.
/// `pending` holds the finals in the echo delay, by line id, with the
/// generation that the engine carries.
@MainActor
private final class LineRecorder: ClosableRecorder {
    enum Phase: String { case Running, Stopping, Stopped }

    var onUtterance: ((Utterance) -> Void)?
    var phase = Phase.Stopped
    var gen: Int
    var pending: [Int: Int] = [:]
    private var stopping: (latch: Latch, task: Task<Void, Never>)?

    init(gen: Int) { self.gen = gen }

    func stop() -> Task<Void, Never> {
        if phase == .Running {
            phase = .Stopping
            let latch = Latch()
            stopping = (latch, Task { @MainActor in _ = await latch.wait() })
        }
        return stopping?.task ?? Task {}
    }

    /// The stop completes: the finals have landed.
    func stopDone() async {
        phase = .Stopped
        if let stopping {
            stopping.latch.open()
            await stopping.task.value
        }
        stopping = nil
    }
}

/// The ids of the lines in a text: each line is "Final n.".
private func lineIds(_ text: String) -> Set<Int> {
    Set(text.matches(of: #/Final (\d+)\./#).compactMap { Int($0.1) })
}

/// A spec map with int keys.
private func intMap(_ value: Any) throws -> [Int: Any] {
    var map: [Int: Any] = [:]
    for (key, item) in try Itf.map(value) { map[try Itf.int(key)] = item }
    return map
}

/// The ids of a spec `Set[Line]`.
private func specLines(_ value: Any) throws -> Set<Int> {
    Set(try Itf.set(value).map { try Itf.int(Itf.field($0, "id")) })
}

@MainActor
private final class Harness {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("advisor-recording-close-trace-\(UUID())")
    let waits = SteppedTeardown()
    private(set) var services: AppServices!
    private(set) var quit: QuitSequence!
    var store: TranscriptStore { services.store }
    var writer: SessionWriter { services.writer }

    var recorders: [Int: LineRecorder] = [:]
    var nextRecorder = 1
    var sessions = 0
    var nextLine = 1
    var nextCard = 1
    var reported: [UnsavedNote] = []
    /// The recovery copy that each session's close or quit kept.
    var copies: [Int: Set<Int>] = [:]
    var exited = false

    // The recording window: TranscriptView's state.
    var open = false
    var ready = false
    var session = false
    var finishing = false
    var waitDrain = 0
    /// A debounced write waits (the view's `onChange` of the store).
    var pending = false
    /// The quit, as the spec's `QuitPhase` tag, with the close that it awaits.
    var quitPhase = "QIdle"
    var quitAwaits = 0
    var quitFinished = true

    var recovery: URL { root.appendingPathComponent("recovery") }

    init() throws {
        try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: true)
        services = AppServices(
            resolveDirectory: { [unowned self] in folder(sessions) },
            recoveryDirectory: recovery,
            closeTimeout: .seconds(3600),
            reportUnsaved: { [unowned self] in reported.append($0) },
            waits: waits)
        quit = QuitSequence(timeout: .seconds(3600), waits: waits, exit: { [unowned self] in exited = true })
    }

    func folder(_ session: Int) -> URL { root.appendingPathComponent("session-\(session)") }

    /// The session of a note, by its folder.
    func session(of note: URL?) -> Int {
        guard let note else { return 0 }
        return Int(note.deletingLastPathComponent().lastPathComponent.dropFirst("session-".count)) ?? -1
    }

    /// The note of session `k` on disk.
    func note(_ k: Int) -> String? {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder(k), includingPropertiesForKeys: nil)) ?? []
        return files.first { $0.pathExtension == "md" }.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    /// Writes of the notes succeed (`ok`) or fail, and so do the recovery copies (`copyOk`).
    func allowWrites(_ ok: Bool, copies copyOk: Bool) {
        for k in 0...sessions {
            try? FileManager.default.setAttributes(
                [.posixPermissions: ok ? 0o755 : 0o555], ofItemAtPath: folder(k).path)
        }
        try? FileManager.default.setAttributes(
            [.posixPermissions: copyOk ? 0o755 : 0o555], ofItemAtPath: recovery.path)
    }

    /// Keep the recovery copy of session `k`, and empty the recovery folder.
    func collectCopy(of k: Int) {
        let files = (try? FileManager.default.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            if let text = try? String(contentsOf: file, encoding: .utf8) { copies[k] = lineIds(text) }
            try? FileManager.default.removeItem(at: file)
        }
    }

    // MARK: The window

    /// The `.task` of the window: `setup()` builds the recorder.
    func setUp() {
        let recorder = LineRecorder(gen: store.sessionGeneration)
        recorders[nextRecorder] = recorder
        nextRecorder += 1
        services.recorder = recorder
        ready = true
    }

    /// `startSession`: a new generation, a new note, and the recorder's start.
    func listen() {
        sessions += 1
        _ = store.beginSession()
        writer.start()
        session = true
        let recorder = services.recorder as? LineRecorder
        recorder?.phase = .Running
        recorder?.gen = store.sessionGeneration
    }

    /// `endSession`.
    func endSession() {
        services.endRecording()
        session = false
    }

    /// `onDisappear`.
    func windowDisappears() {
        if session { endSession() } else { services.recorder?.stop() }
        finishing = false
        services.releaseRecording()
        (open, ready, session, finishing, waitDrain) = (false, false, false, false, 0)
    }

    /// `waitForAgentsThenClose`, up to its poll.
    func waitForAgents() {
        endSession()
        waitDrain = waits.id(of: services.drainRecording())
        finishing = true
    }

    /// `WindowCloseGuard.windowShouldClose`, with the user's `choice`.
    func closeClicked(_ choice: SessionCloseChoice) {
        let inFlight = services.agentsInFlight
        guard inFlight else { return windowDisappears() }
        switch SessionClose.action(agentsInFlight: inFlight, choice: choice) {
        case .closeNow: windowDisappears()
        case .terminateAndClose:
            services.stopAgents()
            windowDisappears()
        case .waitThenClose: waitForAgents()
        case .stayOpen: break
        }
    }

    /// The poll of the "Wait" close, then `closeNow`.
    func waitPoll() {
        writer.flush()
        pending = false
        finishing = false
        windowDisappears()
    }

    // MARK: Agents and lines

    func agentStarts() {
        store.cards.append(Card(
            id: "c\(nextCard)", created: Date(), kind: "answer", title: "Card \(nextCard)", body: "…",
            state: "pending"))
        nextCard += 1
    }

    func agentEnds() {
        guard let idx = store.cards.firstIndex(where: \.isResearching) else { return }
        store.cards[idx].apply(body: "An answer.", state: "done")
        pending = true
    }

    func emitFinal(_ r: Int) {
        guard let recorder = recorders[r] else { return }
        recorder.pending[nextLine] = recorder.gen
        nextLine += 1
    }

    /// The store write of `Recorder.accept`: it drops a final of an old
    /// generation.
    func finalLands(_ r: Int, line: Int, gen: Int) {
        recorders[r]?.pending[line] = nil
        guard gen == store.sessionGeneration else { return }
        store.utterances.append(Utterance(time: Date(), source: .them, text: "Final \(line).", latencyMs: 0))
        pending = true
    }

    func removeFiles() {
        allowWrites(true, copies: true)
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
private func expectAgrees(_ h: Harness, _ state: ItfState, _ clue: Comment) throws {
    let c = try state.variable("c")
    let e = try state.variable("e")
    let a = try state.variable("a")

    // AppServices.
    let services: AppServices = h.services
    let svc = try Itf.field(c, "svc")
    #expect(h.services.isClosingRecording == (try Itf.bool(Itf.field(svc, "closing"))), clue)
    let endTask = try storedProperty("recordingEndTask", of: services, as: Task<Void, Never>?.self)
    let drainTask = try storedProperty("recordingDrainTask", of: services, as: Task<Bool, Never>?.self)
    #expect(h.waits.id(of: endTask) == (try Itf.int(Itf.field(svc, "endTask"))), clue)
    #expect(h.waits.id(of: drainTask) == (try Itf.int(Itf.field(svc, "drainTask"))), clue)
    #expect(h.waits.id(of: h.services.recordingCloseTask) == (try Itf.int(Itf.field(svc, "closeTask"))), clue)
    #expect(
        (try storedProperty("quitting", of: services, as: Bool.self)) == (try Itf.bool(Itf.field(svc, "quitting"))),
        clue)
    let recorder = try Itf.int(Itf.field(svc, "recorder"))
    #expect(h.services.recorder === (recorder == 0 ? nil : h.recorders[recorder]), clue)

    // The writer and the store.
    let w = try Itf.field(c, "w")
    #expect(h.session(of: h.writer.currentFileURL) == (try Itf.int(Itf.field(w, "file"))), clue)
    #expect(h.writer.isSessionActive == (try Itf.bool(Itf.field(w, "active"))), clue)
    #expect(
        ((try storedProperty("ended", of: h.writer, as: Date?.self)) != nil) == (try Itf.bool(Itf.field(w, "ended"))),
        clue)
    #expect(h.pending == (try Itf.bool(Itf.field(w, "pending"))), clue)
    let st = try Itf.field(c, "st")
    #expect(h.store.sessionGeneration == (try Itf.int(Itf.field(st, "gen"))), clue)
    #expect(Set(h.store.utterances.flatMap { lineIds($0.text) }) == (try specLines(Itf.field(st, "lines"))), clue)

    // The window and the quit (the harness's own state).
    let win = try Itf.field(c, "win")
    #expect(h.open == (try Itf.bool(Itf.field(win, "open"))), clue)
    #expect(h.ready == (try Itf.bool(Itf.field(win, "ready"))), clue)
    #expect(h.session == (try Itf.bool(Itf.field(win, "session"))), clue)
    #expect(h.finishing == (try Itf.bool(Itf.field(win, "finishing"))), clue)
    #expect(h.waitDrain == (try Itf.int(Itf.field(win, "waitDrain"))), clue)
    let quit = try Itf.variant(Itf.field(c, "quit"))
    #expect(h.quitPhase == quit.tag, clue)
    if quit.tag == "QAwaitClose" { #expect(h.quitAwaits == (try Itf.int(quit.value)), clue) }
    #expect(h.exited == (quit.tag == "QExited"), clue)

    // The tasks.
    let ends = try intMap(Itf.field(c, "ends"))
    let drains = try intMap(Itf.field(c, "drains"))
    let closes = try intMap(Itf.field(c, "closes"))
    #expect(Set(h.waits.held.filter { $0.value.kind == .end }.keys) == Set(ends.keys), clue)
    #expect(Set(h.waits.held.filter { $0.value.kind == .drain }.keys) == Set(drains.keys), clue)
    #expect(Set(h.waits.held.filter { $0.value.kind == .close }.keys) == Set(closes.keys), clue)
    for (id, end) in ends {
        let held = h.waits.held[id]
        #expect(held?.task?.isCancelled == (try Itf.bool(Itf.field(end, "cancelled"))), clue)
        #expect(held?.done == (try Itf.bool(Itf.field(end, "done"))), clue)
    }
    for (id, drain) in drains {
        let result: Bool? = switch try Itf.variant(Itf.field(drain, "result")).tag {
        case "DStopped": true
        case "DTimedOut": false
        default: nil
        }
        #expect(h.waits.held[id]?.result == result, clue)
    }
    for (id, close) in closes {
        #expect(h.waits.held[id]?.done == (try Itf.bool(Itf.field(close, "done"))), clue)
    }

    // The recorders and the agents.
    let recs = try intMap(Itf.field(e, "recs"))
    #expect(Set(h.recorders.keys) == Set(recs.keys), clue)
    for (r, rec) in recs {
        let recorder = h.recorders[r]
        #expect(recorder?.phase.rawValue == (try Itf.variant(Itf.field(rec, "phase")).tag), clue)
        #expect(recorder?.gen == (try Itf.int(Itf.field(rec, "gen"))), clue)
        #expect(Set(recorder?.pending.keys.map { $0 } ?? []) == (try specLines(Itf.field(rec, "pending"))), clue)
    }
    #expect(h.store.cards.filter(\.isResearching).count == (try Itf.int(Itf.field(e, "agents"))), clue)

    // What the user keeps: the notes on disk, the recovery copies, the reports.
    let disk = try intMap(Itf.field(a, "disk"))
    let diskEnded = try intMap(Itf.field(a, "diskEnded"))
    let recovery = try intMap(Itf.field(a, "recovery"))
    for k in 1...max(h.sessions, 1) where k <= h.sessions {
        let note = h.note(k) ?? ""
        #expect(lineIds(note) == (try specLines(disk[k] as Any)), "\(clue.rawValue), note \(k)")
        let ended = note.split(separator: "\n").contains { $0.hasPrefix("ended:") }
        #expect(ended == (try Itf.bool(diskEnded[k])), "\(clue.rawValue), note \(k)")
        #expect((h.copies[k] ?? []) == (try specLines(recovery[k] as Any)), "\(clue.rawValue), copy \(k)")
    }
    let reported = Set(try Itf.set(Itf.field(a, "reported")).map { try Itf.int($0) })
    #expect(Set(h.reported.map { h.session(of: $0.note) }) == reported, clue)
}

@MainActor
@Test(arguments: traces.files)
func recordingCloseFollowsTheQuintTrace(_ file: String) async throws {
    try await replayRecordingClose(traces.states(of: file), named: file)
    try traces.recordReplay(of: file)
}

@MainActor
@Test func quitSavesTheTailFinalsScenario() async throws {
    let file = "quitSavesTheTailFinalsTest.itf.json"
    let scenarios = ItfTraces(spec: "RecordingClose-scenarios")
    let states = try scenarios.states(of: file)
    try #require(states.contains { $0.action == "quitCloseDone" })
    try await replayRecordingClose(states, named: file)
    try scenarios.recordReplay(of: file)
}

@MainActor
private func replayRecordingClose(_ states: [ItfState], named file: String) async throws {
    let h = try Harness()
    defer { h.removeFiles() }
    try expectAgrees(h, states[0], Comment(rawValue: "\(file), state 0"))

    for state in states.dropFirst() {
        let clue = Comment(rawValue: "\(file), state \(state.index), after \(state.action)")
        switch state.action {
        case "openWindow":
            h.open = true
        case "setUp":
            h.setUp()
        case "listen":
            h.listen()
        case "userStop":
            h.services.recorder?.stop()
        case "userResume":
            let recorder = h.services.recorder as? LineRecorder
            recorder?.phase = .Running
            recorder?.gen = h.store.sessionGeneration
        case "emitFinal":
            h.emitFinal(try Itf.int(state.pick("r")))
        case "finalLands":
            let line = try state.pick("l")
            h.finalLands(
                try Itf.int(state.pick("r")), line: try Itf.int(Itf.field(line, "id")),
                gen: try Itf.int(Itf.field(line, "gen")))
        case "stopDone":
            await h.recorders[try Itf.int(state.pick("r"))]?.stopDone()
        case "agentStarts":
            h.agentStarts()
        case "agentEnds":
            h.agentEnds()
        case "closeClicked":
            let choice = try Itf.variant(state.pick("choice")).tag
            h.closeClicked(choice == "Wait" ? .wait : .terminate)
        case "waitPoll":
            h.waitPoll()
        case "endResumes":
            try await h.waits.resume(try Itf.int(state.pick("endId")))
        case "drainWorkDone":
            try await h.waits.resume(try Itf.int(state.pick("drainId")), true)
        case "drainDeadline":
            try await h.waits.resume(try Itf.int(state.pick("drainId")), false)
        case "closeResumes":
            let k = h.session(of: h.writer.currentFileURL)
            h.allowWrites(try state.pickedSuccess(), copies: try Itf.bool(state.pick("copyOk")))
            try await h.waits.resume(try Itf.int(state.pick("closeId")))
            h.allowWrites(true, copies: true)
            h.collectCopy(of: k)
            h.pending = true
        case "debouncedWrite":
            h.writer.flush()
            h.pending = false
        case "cmdQ":
            let services = h.services!
            _ = h.quit.start(shutdown: { services.shutdown() }, finish: { services.finishQuit() })
            h.quitPhase = "QPending"
        case "quitShutdown":
            await h.waits.beginQuit()
            if let teardown = h.waits.quitTeardown {
                h.quitPhase = "QAwaitClose"
                h.quitAwaits = h.waits.id(of: teardown)
            } else {
                h.quitPhase = "QShutdownDone"
            }
        case "quitCloseDone":
            h.quitPhase = "QShutdownDone"
            h.quitFinished = true
        case "quitDeadline":
            h.quitPhase = "QCutOff"
            h.quitFinished = false
        case "quitFinish":
            let k = h.session(of: h.writer.currentFileURL)
            h.allowWrites(try state.pickedSuccess(), copies: try Itf.bool(state.pick("copyOk")))
            await h.waits.endQuit(finished: h.quitFinished)
            h.allowWrites(true, copies: true)
            h.collectCopy(of: k)
            h.pending = false
            h.quitPhase = "QExited"
        case "timePasses":
            // The spec's clock: the harness holds each wait until the spec's
            // step for it, so time has nothing to move here.
            break
        case "afterExit":
            #expect(h.exited, clue)
        default:
            Issue.record("\(clue.rawValue): unknown action")
        }
        try expectAgrees(h, state, clue)
    }
}

/// #140 through the ports: a close that gave up at its deadline cancels the
/// end task, so the stop that completes later does not end the next
/// session's note (quint/RecordingClose.qnt, `aLateStopDoesNotEndTheNextSessionTest`).
@MainActor
@Test func aStopAfterTheDeadlineLeavesTheNextNote() async throws {
    let h = try Harness()
    defer { h.removeFiles() }
    h.open = true
    h.setUp()
    h.listen()
    h.closeClicked(.wait)                 // end 1, drain 2, close 3
    try await h.waits.resume(2, false)    // the deadline
    try await h.waits.resume(3)           // the close saves and releases note 1
    h.open = true
    h.setUp()
    h.listen()                            // note 2
    await h.recorders[1]?.stopDone()      // the old recorder stops at last
    try await h.waits.resume(1)
    #expect(h.waits.held[1]?.task?.isCancelled == true)
    #expect(h.writer.isSessionActive)
    #expect(h.session(of: h.writer.currentFileURL) == 2)
}
