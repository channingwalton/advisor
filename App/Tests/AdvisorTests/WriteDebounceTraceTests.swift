import Foundation
import Testing

@testable import Advisor

// Replays the traces of quint/WriteDebounce.qnt on the real WriteDebounce.
// After each step it compares the result of `delay(forChangeAt:)` and the
// private `firstChange` with the state of the spec. The spec time `now` is in
// whole seconds after `t0`. `quint/generate-traces.sh` writes the traces (see
// quint/README.md).

private let traces = ItfTraces(spec: "WriteDebounce")

private let t0 = SuspendingClock().now

/// The constants of the instance WriteDebounceSmall.
private let quiet = 2
private let maximum = 10

/// The code state that the spec models: `firstChange`, in seconds after `t0`.
private struct DebounceState: Equatable {
    var firstChange: Int?
}

private func seconds(_ instant: SuspendingClock.Instant) -> Int {
    Int((instant - t0).components.seconds)
}

private func specState(_ state: ItfState) throws -> DebounceState {
    DebounceState(firstChange: try Itf.optionalInt(state.variable("firstChange")))
}

private func realState(_ debounce: WriteDebounce) throws -> DebounceState {
    let first: SuspendingClock.Instant? = try storedProperty("firstChange", of: debounce)
    return DebounceState(firstChange: first.map(seconds))
}

@Test func theWriteDebounceTracesExist() {
    #expect(!traces.files.isEmpty, "\(traces.noTraces)")
}

@Test(arguments: traces.files)
func writeDebounceFollowsTheQuintTrace(_ file: String) throws {
    let states = try traces.states(of: file)
    var debounce = WriteDebounce()
    debounce.quiet = .seconds(quiet)
    debounce.maximum = .seconds(maximum)
    let first = (real: try realState(debounce), spec: try specState(states[0]))
    #expect(first.real == first.spec, "\(file), state 0")

    for state in states.dropFirst() {
        let clue = Comment(rawValue: "\(file), state \(state.index), after \(state.action)")
        let now = t0 + .seconds(try Itf.int(state.variable("now")))
        switch state.action {
        case "tick":
            break
        case "delay":
            let delay = debounce.delay(forChangeAt: now)
            let lastDelay = Duration.seconds(try Itf.int(state.variable("lastDelay")))
            #expect(delay == lastDelay, clue)
        case "written":
            debounce.written()
        default:
            Issue.record("\(clue.rawValue): unknown action")
        }
        let (real, spec) = (try realState(debounce), try specState(state))
        #expect(real == spec, clue)
    }
    try traces.recordReplay(of: file)
}
