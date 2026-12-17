import Foundation

/// The callbacks and timers of `SidecarManager`. `LiveSidecarTasks` runs each
/// one on the main actor. A replay test holds each one until its step in
/// quint/SidecarSupervisor.qnt, so that it takes the spec's steps one at a
/// time.
protocol SidecarTasks: Sendable {
    /// A callback of the sidecar process, on any thread: `step` runs on the
    /// main actor.
    func report(_ step: @escaping @MainActor () -> Void)
    /// The backoff of a restart, and the exit timer of a discarded process:
    /// `step` runs after `delay`.
    @MainActor
    func run(after delay: TimeInterval, _ step: @escaping @MainActor () -> Void)
}

/// The app's callbacks and timers.
struct LiveSidecarTasks: SidecarTasks {
    func report(_ step: @escaping @MainActor () -> Void) {
        Task { @MainActor in step() }
    }

    @MainActor
    func run(after delay: TimeInterval, _ step: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            MainActor.assumeIsolated { step() }
        }
    }
}
