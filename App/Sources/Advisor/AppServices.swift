import Foundation

/// Launch-lifetime owner of the services that must outlive any single window:
/// the shared transcript `store`, the `sidecar` agent process, and the session
/// `writer`. These start once at app launch so the Sessions browser can answer
/// questions about saved transcripts before (or without) a recording window
/// ever opening. The `Recorder` (the audio device) is deliberately *not* owned
/// here — it is built on demand by the recording window and only referenced
/// weakly so close and termination cleanup can reach it while that window lives.
@MainActor
final class AppServices: ObservableObject {
    let store: TranscriptStore
    let sidecar: SidecarManager
    let writer: SessionWriter
    /// Set by the recording window when it builds its `Recorder`; weak so closing
    /// that window releases the audio device after its queued teardown completes.
    weak var recorder: (any ClosableRecorder)?

    @Published private(set) var isClosingRecording = false
    private(set) var recordingCloseTask: Task<Void, Never>?
    private var recordingEndTask: Task<Void, Never>?
    private var recordingDrainTask: Task<Bool, Never>?

    private var started = false
    /// The most the close waits for the recorder to stop (issue #140).
    private let closeTimeout: Duration
    /// Where the close keeps a note whose final save failed.
    private let recoveryDirectory: URL
    /// Tells the user about a note whose final save failed at a window close.
    private let reportUnsaved: @MainActor (UnsavedNote) -> Void
    /// Set by ⌘Q: no report then, because an alert cannot outlive the exit.
    private var quitting = false
    /// Starts the tasks of the close (quint/RecordingClose.qnt).
    private let waits: any CloseWaits

    init(
        resolveDirectory: @escaping () -> URL = { SessionArchive.directory },
        recoveryDirectory: URL = SessionArchive.recoveryDirectory,
        closeTimeout: Duration = Deadline.recordingTeardown,
        makeSidecar: @MainActor (TranscriptStore) -> SidecarManager = { SidecarManager(store: $0) },
        reportUnsaved: @escaping @MainActor (UnsavedNote) -> Void = UnsavedNoteAlert.show,
        waits: any CloseWaits = LiveTeardownWaits()
    ) {
        let store = TranscriptStore()
        self.store = store
        self.sidecar = makeSidecar(store)
        self.writer = SessionWriter(store: store, resolveDirectory: resolveDirectory)
        self.recoveryDirectory = recoveryDirectory
        self.closeTimeout = closeTimeout
        self.reportUnsaved = reportUnsaved
        self.waits = waits
    }

    /// Whether agent work for the recording still runs: a card that researches,
    /// or a request whose card has not come yet. The close guard and the
    /// "Wait" close ask this.
    var agentsInFlight: Bool {
        store.cards.contains { $0.isResearching } || sidecar.isAwaitingCards
    }

    /// Whether the live summary is under way: a new summary that awaits its
    /// card, or a summary card that researches. Summarise is off meanwhile.
    var summaryInFlight: Bool {
        sidecar.isAwaitingSummary || store.cards.contains { $0.kind == "summary" && $0.isResearching }
    }

    /// Stop and Close: cancel every card that researches, and mark it
    /// cancelled so the final note write shows it. A request whose card has
    /// not come yet is given up, so its card is refused and cancelled when it
    /// comes. The shared sidecar keeps running for the Sessions browser.
    func stopAgents() {
        for idx in store.cards.indices where store.cards[idx].isResearching {
            sidecar.sendCancel(store.cards[idx].runId)
            store.cards[idx].cancel()
        }
        sidecar.abandonAwaitedCards()
    }

    /// End capture, retaining ownership while the close guard waits for cards.
    @discardableResult
    func endRecording() -> Task<Void, Never> {
        if let recordingEndTask { return recordingEndTask }
        recorder?.onUtterance = nil
        let stop = recorder?.stop()
        sidecar.sendSessionEnd()
        let task = waits.afterStop(stop) { [writer] in
            // A close that gave up at its deadline cancels this task. The note
            // is released by then, and the writer may hold the next session.
            guard !Task.isCancelled else { return }
            writer.end()
        }
        recordingEndTask = task
        return task
    }

    /// End capture and wait for the recorder to stop, at most `closeTimeout`
    /// (#140). True when it stopped in time. The "Wait" close and the close
    /// task share this one wait, so a wedged speech engine holds neither of
    /// them past one deadline.
    @discardableResult
    func drainRecording() -> Task<Bool, Never> {
        if let recordingDrainTask { return recordingDrainTask }
        let task = waits.drain(endRecording(), atMost: closeTimeout)
        recordingDrainTask = task
        return task
    }

    /// The recording window can disappear before speech teardown completes.
    /// Keep its finalisation alive independently of SwiftUI's cancelled tasks.
    /// A recorder that does not stop within `closeTimeout` is left behind, so a
    /// wedged speech engine cannot hold the note or a reopened window (#140).
    @discardableResult
    func releaseRecording() -> Task<Void, Never> {
        if let recordingCloseTask { return recordingCloseTask }
        isClosingRecording = true
        let end = endRecording()
        let drain = drainRecording()
        let task = waits.afterDrain(drain) { [self] stopped in finishClose(stopped: stopped, end: end) }
        recordingCloseTask = task
        return task
    }

    /// The close task after its drain (`stopped`: the recorder stopped in
    /// time): save the note, release it, and clear the store.
    private func finishClose(stopped: Bool, end: Task<Void, Never>) {
        if !stopped {
            end.cancel()
            if writer.isSessionActive { writer.end() }
        }
        // Cards may have finished while the close guard waited. Save them
        // before releasing ownership, then retire the old STT generation.
        // The store is cleared below, so a failed save keeps a copy.
        let unsaved = writer.saveFinal(recoveringInto: recoveryDirectory)
        writer.releaseNote()
        TranscriptWindowContext.shared.liveFileURL = nil
        // A card still on its way for this recording must not enter the
        // next, and one that still researches can land nowhere now.
        sidecar.closeRecording()
        for card in store.cards where card.isResearching { sidecar.sendCancel(card.runId) }
        store.sessionGeneration += 1
        store.utterances = []
        store.cards = []
        store.notes = []
        store.volatile = [:]
        recorder = nil
        recordingEndTask = nil
        recordingDrainTask = nil
        recordingCloseTask = nil
        isClosingRecording = false
        if let unsaved, !quitting { reportUnsaved(unsaved) }
    }

    /// Start the sidecar and publish the shared handles the Sessions browser
    /// reads (it observes `TranscriptWindowContext.shared`, not this object).
    /// Idempotent — the launch scene's `.task` may re-run.
    func start(lanes: Int) {
        guard !started else { return }
        started = true
        sidecar.start()
        sidecar.sendLanes(lanes)
        TranscriptWindowContext.shared.sidecar = sidecar
        TranscriptWindowContext.shared.writer = writer
        AppDelegate.shared?.quitting = self
    }
}

extension AppServices: Quitting {
    /// ⌘Q (AppDelegate runs this through `QuitSequence`, before `_exit(0)`):
    /// close the recording exactly as closing its window does — microphone text
    /// in the echo delay and the finals the speech engines emit while stopping
    /// reach the note, which is flushed and released, with the window's
    /// controls locked meanwhile (`isClosingRecording`). Joins a close already
    /// under way, and returns the close for `QuitSequence` to wait for. With no
    /// recording window, note or close, there is nothing to do (nil).
    func shutdown() -> Task<Void, Never>? {
        quitting = true
        guard recorder != nil || writer.currentFileURL != nil || recordingCloseTask != nil else { return nil }
        return releaseRecording()
    }

    /// The final step of ⌘Q, run even if `shutdown` was cut off at the
    /// deadline: save synchronously — ending the session first if it is still
    /// recording, so an ended session keeps its end time, and keeping a
    /// recovery copy if the save fails (both no-ops once the close has
    /// released the note) — then close
    /// the node child's stdin and give it a moment to exit on its own (taking
    /// its CLI children with it) before the app's own exit; a sidecar still
    /// running after that is terminated. The clean exit takes tens of
    /// milliseconds; the second is the most a wedged sidecar can add to ⌘Q on
    /// top of `shutdown`'s deadline.
    func finishQuit() {
        if writer.isSessionActive { writer.markEnded() }
        _ = writer.saveFinal(recoveringInto: recoveryDirectory)
        sidecar.stopForExit(waitingUpTo: 1)
    }
}

/// What the close needs of the recording window's recorder (`Recorder`).
protocol ClosableRecorder: AnyObject {
    @MainActor var onUtterance: ((Utterance) -> Void)? { get set }
    @MainActor @discardableResult func stop() -> Task<Void, Never>
}

extension Recorder: ClosableRecorder {}
