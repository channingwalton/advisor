import Foundation

/// The tasks of the recorder's lifecycle (`Recorder`). `LiveRecorderTasks`
/// starts each one at once, on the main actor. A replay test holds each task
/// until its step in quint/RecorderLifecycle.qnt, so that it takes the spec's
/// steps one at a time.
protocol RecorderTasks: Sendable {
    /// The lifecycle chain: `operation` runs when `previous` is done.
    @MainActor
    func run(
        after previous: Task<Void, Never>?, _ operation: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never>
    /// A callback of an engine or a capture source, on any thread: `step` runs
    /// on the main actor.
    func report(_ step: @escaping @MainActor () -> Void)
    /// The retry of a failed source restart: `step` runs after `delay`.
    @MainActor
    func retry(after delay: Duration, _ step: @escaping @MainActor () -> Void)
}

/// The app's tasks.
struct LiveRecorderTasks: RecorderTasks {
    @MainActor
    func run(
        after previous: Task<Void, Never>?, _ operation: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        Task { @MainActor in
            await previous?.value
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    func report(_ step: @escaping @MainActor () -> Void) {
        Task { @MainActor in step() }
    }

    @MainActor
    func retry(after delay: Duration, _ step: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: delay)
            step()
        }
    }
}
