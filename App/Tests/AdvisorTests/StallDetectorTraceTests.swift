import Foundation
import Testing

@testable import Advisor

// Replays the traces of quint/StallDetector.qnt on the real StallDetector.
// After each step it compares the result of `ping(at:)`, `check(at:)` and
// `replied(at:)`, and the private `pending` and `reported`, with the state of
// the spec. The spec time `now` is in whole seconds after `t0`.
// `quint/generate-traces.sh` writes the traces (see quint/README.md).

private let traces = ItfTraces(spec: "StallDetector")

private let t0 = SuspendingClock().now

/// The constant of the instance StallDetectorReplay.
private let threshold = 3

/// The code state that the spec models, in seconds after `t0`.
private struct DetectorState: Equatable {
    var pending: Int?
    var reported: Bool
}

private func seconds(_ duration: Duration) -> Int {
    Int(duration.components.seconds)
}

private func specState(_ state: ItfState) throws -> DetectorState {
    DetectorState(
        pending: try Itf.optionalInt(state.variable("pending")),
        reported: try Itf.bool(state.variable("reported")))
}

private func realState(_ detector: StallDetector) throws -> DetectorState {
    let pending: SuspendingClock.Instant? = try storedProperty("pending", of: detector)
    return DetectorState(
        pending: pending.map { seconds($0 - t0) },
        reported: try storedProperty("reported", of: detector))
}

@Test func theStallDetectorTracesExist() {
    #expect(!traces.files.isEmpty, "\(traces.noTraces)")
}

@Test(arguments: traces.files)
func stallDetectorFollowsTheQuintTrace(_ file: String) throws {
    let states = try traces.states(of: file)
    var detector = StallDetector(threshold: .seconds(threshold))
    let first = (real: try realState(detector), spec: try specState(states[0]))
    #expect(first.real == first.spec, "\(file), state 0")

    for state in states.dropFirst() {
        let clue = Comment(rawValue: "\(file), state \(state.index), after \(state.action)")
        let now = t0 + .seconds(try Itf.int(state.variable("now")))
        switch state.action {
        case "tick":
            break
        case "ping":
            let sent = detector.ping(at: now)
            let lastPinged = try Itf.bool(state.variable("lastPinged"))
            #expect(sent == lastPinged, clue)
        case "check":
            let stall = detector.check(at: now).map(seconds)
            let lastStall = try Itf.optionalInt(state.variable("lastStall"))
            #expect(stall == lastStall, clue)
        case "replied":
            let stall = detector.replied(at: now).map(seconds)
            let lastReplied = try Itf.optionalInt(state.variable("lastReplied"))
            #expect(stall == lastReplied, clue)
        default:
            Issue.record("\(clue.rawValue): unknown action")
        }
        let (real, spec) = (try realState(detector), try specState(state))
        #expect(real == spec, clue)
    }
    try traces.recordReplay(of: file)
}
