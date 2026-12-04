import Foundation

@testable import Advisor

// Test support for `RecordingControl`: a recorder and a clock that the test
// drives, step by step, as quint/RecordingControl.qnt does.

/// A clock in whole seconds that the test moves.
@MainActor
final class TestClock {
    var seconds = 0

    /// The clock as `RecordingControl` reads it.
    var now: () -> Date {
        { [unowned self] in Date(timeIntervalSinceReferenceDate: TimeInterval(seconds)) }
    }

    /// The seconds of a date on this clock.
    static func seconds(_ date: Date) -> Int {
        Int(date.timeIntervalSinceReferenceDate)
    }
}

/// A gate that a task waits at until the test opens it. A gate that is open
/// lets each later wait through at once.
@MainActor
private final class Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

/// A recorder that the test drives. As `Recorder` does, a start or a stop sets
/// `listening` to false at once, and a stop or a newer start supersedes the
/// start that runs. The test ends each start (`end`), and then lets its task
/// end (`release`), so that the control's task resumes at the step that the
/// test chooses.
@MainActor
final class ScriptedRecorder: RecorderLifecycleProtocol {
    private let store: TranscriptStore
    /// The id of the next start: 1, 2 and so on, as the spec counts them.
    private(set) var nextId = 1
    /// The start that no stop or newer start superseded (0: none).
    private(set) var current = 0
    private var gates: [Int: Gate] = [:]
    private var operations: [Int: Task<Void, Never>] = [:]

    init(store: TranscriptStore) {
        self.store = store
    }

    func start(device: InputDevice?, captureSystem: Bool) -> Task<Void, Never> {
        let id = nextId
        nextId += 1
        current = id
        store.listening = false
        let gate = Gate()
        gates[id] = gate
        let operation = Task { @MainActor in await gate.wait() }
        operations[id] = operation
        return operation
    }

    @discardableResult
    func stop() -> Task<Void, Never> {
        current = 0
        store.listening = false
        return Task {}
    }

    /// The start `id` ends, with the capture running (`ok`) or not. Only the
    /// current start, if the control did not cancel it, changes `listening`.
    func end(_ id: Int, ok: Bool) {
        guard id == current, operations[id]?.isCancelled == false else { return }
        current = 0
        if ok { store.listening = true }
    }

    /// The task of the start `id` ends.
    func release(_ id: Int) {
        gates[id]?.open()
    }

    /// Let every start's task end, so that no task waits after the test.
    func releaseAll() {
        gates.values.forEach { $0.open() }
    }
}
