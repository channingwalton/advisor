import Foundation
import Testing

@testable import Advisor

// Replays the traces of quint/RestartBudget.qnt on the real RestartBudget.
// After each step it compares the result of `take(at:)` and the private
// `attempts` with the state of the spec. The spec time `now` is in whole
// seconds after `start`. `quint/generate-traces.sh` writes the traces (see
// quint/README.md).

private let traces = ItfTraces(spec: "RestartBudget")

private let start = Date(timeIntervalSince1970: 1_000)

/// The constants of the instance RestartBudgetSmall.
private let limit = 2
private let window = 6

/// The code state that the spec models: `attempts`, in seconds after `start`.
private struct BudgetState: Equatable {
    var attempts: [Int]
}

private func specState(_ state: ItfState) throws -> BudgetState {
    BudgetState(attempts: try Itf.list(state.variable("attempts")).map(Itf.int))
}

private func realState(_ budget: RestartBudget) throws -> BudgetState {
    let attempts: [Date] = try storedProperty("attempts", of: budget)
    return BudgetState(attempts: attempts.map { Int($0.timeIntervalSince(start)) })
}

@Test func theRestartBudgetTracesExist() {
    #expect(!traces.files.isEmpty, "\(traces.noTraces)")
}

@Test(arguments: traces.files)
func restartBudgetFollowsTheQuintTrace(_ file: String) throws {
    let states = try traces.states(of: file)
    var budget = RestartBudget(limit: limit, window: TimeInterval(window))
    let first = (real: try realState(budget), spec: try specState(states[0]))
    #expect(first.real == first.spec, "\(file), state 0")

    for state in states.dropFirst() {
        let clue = Comment(rawValue: "\(file), state \(state.index), after \(state.action)")
        let now = start.addingTimeInterval(TimeInterval(try Itf.int(state.variable("now"))))
        switch state.action {
        case "tick":
            break
        case "take":
            let granted = budget.take(at: now)
            let lastGranted = try Itf.bool(state.variable("lastGranted"))
            #expect(granted == lastGranted, clue)
        default:
            Issue.record("\(clue.rawValue): unknown action")
        }
        let (real, spec) = (try realState(budget), try specState(state))
        #expect(real == spec, clue)
        #expect(budget.limit == limit && budget.window == TimeInterval(window), clue)
    }
    try traces.recordReplay(of: file)
}
