import Foundation

/// The waits of the recording close (`AppServices`). Each method starts a
/// task that waits, then runs `step` in that task on the main actor, so
/// `Task.isCancelled` in `step` is the task's own. `LiveTeardownWaits` waits
/// for real. A replay test holds each task until its step in
/// quint/RecordingClose.qnt, so that it takes the spec's steps one at a time.
protocol CloseWaits {
    /// The end task: `step` runs when `stop` is done (at once with no stop).
    @MainActor
    func afterStop(_ stop: Task<Void, Never>?, _ step: @escaping @MainActor () -> Void) -> Task<Void, Never>
    /// The drain: true when `end` is done within `timeout`.
    @MainActor
    func drain(_ end: Task<Void, Never>, atMost timeout: Duration) -> Task<Bool, Never>
    /// The close task: `step` runs with the drain's result.
    @MainActor
    func afterDrain(_ drain: Task<Bool, Never>, _ step: @escaping @MainActor (Bool) -> Void) -> Task<Void, Never>
}

/// The wait of ⌘Q (`QuitSequence`).
protocol QuitWaits {
    /// The quit task: its first turn runs `begin`, which starts the teardown
    /// and returns the task to wait for (nil: nothing). Then `step` runs, with
    /// true when that task is done within `timeout`, or false at the deadline.
    @MainActor
    func quit(
        atMost timeout: Duration,
        begin: @escaping @MainActor () -> Task<Void, Never>?,
        _ step: @escaping @MainActor (Bool) -> Void
    ) -> Task<Void, Never>
}

/// The app's waits: tasks on the main actor, with `Deadline.wait`.
struct LiveTeardownWaits: CloseWaits, QuitWaits {
    @MainActor
    func afterStop(_ stop: Task<Void, Never>?, _ step: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        Task { @MainActor in
            await stop?.value
            step()
        }
    }

    @MainActor
    func drain(_ end: Task<Void, Never>, atMost timeout: Duration) -> Task<Bool, Never> {
        Task { @MainActor in
            let stopped = await Deadline.wait(atMost: timeout, for: { await end.value })
            if !stopped {
                appLog.write("[advisor] close: recorder still stopping after \(timeout) — the close goes on without it")
            }
            return stopped
        }
    }

    @MainActor
    func afterDrain(_ drain: Task<Bool, Never>, _ step: @escaping @MainActor (Bool) -> Void) -> Task<Void, Never> {
        Task { @MainActor in step(await drain.value) }
    }

    @MainActor
    func quit(
        atMost timeout: Duration,
        begin: @escaping @MainActor () -> Task<Void, Never>?,
        _ step: @escaping @MainActor (Bool) -> Void
    ) -> Task<Void, Never> {
        Task { @MainActor in
            let teardown = begin()
            step(await Deadline.wait(atMost: timeout, for: { await teardown?.value }))
        }
    }
}
