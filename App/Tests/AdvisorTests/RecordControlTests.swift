import Foundation
import Testing

@testable import Advisor

@Test func listeningIsRecordingRegardlessOfStoppedFlag() {
    #expect(RecordControl.state(listening: true, stopped: false) == .recording)
    // A stopped-flag residue during resume start-up still reads as recording.
    #expect(RecordControl.state(listening: true, stopped: true) == .recording)
}

@Test func notListeningWithStoppedSessionIsResumable() {
    #expect(RecordControl.state(listening: false, stopped: true) == .stopped)
}

@Test func noSessionIsIdle() {
    #expect(RecordControl.state(listening: false, stopped: false) == .idle)
}

@Test func resumeExcludesTheStoppedSpanFromElapsed() {
    let start = Date(timeIntervalSince1970: 1_000)
    let stoppedAt = Date(timeIntervalSince1970: 1_030) // 30 s of recording
    let now = Date(timeIntervalSince1970: 1_100) // stopped for 70 s
    let resumed = RecordControl.resumedStart(start, stoppedAt: stoppedAt, now: now)
    // Elapsed at the resume moment must still read 30 s, not 100 s.
    #expect(now.timeIntervalSince(resumed) == 30)
    #expect(resumed == Date(timeIntervalSince1970: 1_070))
}

/// A Stop as soon as a Resume's capture starts keeps the recorded time. The
/// timer does not jump on by the stopped span (quint/RecordingControl.qnt,
/// `aStopAtTheStartOfAResumeFreezesTheTimerTest`).
@MainActor
@Test func aStopAtTheStartOfAResumeFreezesTheTimer() async throws {
    let store = TranscriptStore()
    let recorder = ScriptedRecorder(store: store)
    let clock = TestClock()
    let control = RecordingControl(store: store, now: clock.now)
    let listen = try #require(control.start(recorder: recorder, device: nil, captureSystem: false))
    recorder.end(1, ok: true)
    recorder.release(1)
    await listen.value
    clock.seconds = 2  // 2 s of recording
    control.stop(recorder: recorder)
    clock.seconds = 5  // 3 s stopped
    let resume = try #require(control.resume(recorder: recorder, device: nil, captureSystem: false))
    recorder.end(2, ok: true)  // the capture starts
    control.stop(recorder: recorder)  // in the same turn of the main actor
    recorder.release(2)
    await resume.value
    let start = try #require(control.sessionStart)
    let stoppedAt = try #require(control.stoppedAt)
    #expect(stoppedAt.timeIntervalSince(start) == 2)
}
