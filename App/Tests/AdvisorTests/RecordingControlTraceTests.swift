import Foundation
import Testing

@testable import Advisor

// Replays the traces of quint/RecordingControl.qnt on the real
// RecordingControl, with a ScriptedRecorder and a TestClock. After each step,
// it compares `sessionStart`, `stoppedAt` and `isStarting` with the spec's
// `rc`, and `listening` with the spec's recorder. A start's task resumes
// only at the spec's `completes`: the recorder keeps the task open until then.
// `quint/generate-traces.sh` writes the traces (see quint/README.md).

private let traces = ItfTraces(spec: "RecordingControl")

@Test func theRecordingControlTracesExist() {
    #expect(!traces.files.isEmpty, "\(traces.noTraces)")
}

@MainActor
private func expectAgrees(
    _ control: RecordingControl, _ store: TranscriptStore, _ state: ItfState, _ clue: Comment
) throws {
    let rc = try state.variable("rc")
    let rec = try Itf.field(state.variable("env"), "rec")
    #expect(control.sessionStart.map(TestClock.seconds) == (try Itf.optionalInt(Itf.field(rc, "sessionStart"))), clue)
    #expect(control.stoppedAt.map(TestClock.seconds) == (try Itf.optionalInt(Itf.field(rc, "stoppedAt"))), clue)
    #expect(control.isStarting == (try Itf.bool(Itf.field(rc, "isStarting"))), clue)
    #expect(store.listening == (try Itf.bool(Itf.field(rec, "listening"))), clue)
}

@MainActor
@Test(arguments: traces.files)
func recordingControlFollowsTheQuintTrace(_ file: String) async throws {
    let states = try traces.states(of: file)
    let store = TranscriptStore()
    let recorder = ScriptedRecorder(store: store)
    let clock = TestClock()
    let control = RecordingControl(store: store, now: clock.now)
    // The task of each start, by the spec's id.
    var tasks: [Int: Task<Void, Never>] = [:]
    try expectAgrees(control, store, states[0], Comment(rawValue: "\(file), state 0"))

    for state in states.dropFirst() {
        let clue = Comment(rawValue: "\(file), state \(state.index), after \(state.action)")
        switch state.action {
        case "tick":
            clock.seconds += try Itf.int(state.pick("dt"))
        case "listen":
            let id = recorder.nextId
            tasks[id] = try #require(control.start(recorder: recorder, device: nil, captureSystem: false), clue)
        case "stop":
            control.stop(recorder: recorder)
        case "resume":
            let id = recorder.nextId
            tasks[id] = try #require(control.resume(recorder: recorder, device: nil, captureSystem: false), clue)
        case "opEnds":
            recorder.end(try Itf.int(state.pick("op")), ok: try state.pickedSuccess())
        case "autoStop":
            recorder.stop()
        case "completes":
            let id = try Itf.int(state.pick("task"))
            recorder.release(id)
            await (try #require(tasks[id], clue)).value
        case "endSession":
            // TranscriptView.endSession: cancel the start, stop the recorder
            // (AppServices.endRecording), then end the session.
            control.cancelStart()
            recorder.stop()
            control.end()
        default:
            Issue.record("\(clue.rawValue): unknown action")
        }
        try expectAgrees(control, store, state, clue)
    }
    recorder.releaseAll()
    for task in tasks.values { await task.value }
    try traces.recordReplay(of: file)
}
