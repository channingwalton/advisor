import Foundation
import Testing

@testable import Advisor

// Replays the traces of quint/DocumentRequestHandlers.qnt on the real
// DocumentRequestHandlers. Each registered handler writes the frames that it
// gets to a log. After each step the test compares the keys of the private
// `handlers`, `count` and the logs with `handlers` and `delivered` in the
// spec. A spec request id `n` is the request id "n".
// `quint/generate-traces.sh` writes the traces (see quint/README.md).

private let traces = ItfTraces(spec: "DocumentRequestHandlers")

private struct Frame: Equatable, CustomStringConvertible {
    var body: String
    var state: String

    var description: String { "\(body)/\(state)" }
}

/// The state that the spec models: the request ids with a handler, and the
/// frames that each request's handler got.
private struct HandlersState: Equatable {
    var handlers: Set<String>
    var delivered: [String: [Frame]]
}

private func specState(_ state: ItfState) throws -> HandlersState {
    let ids = try Itf.set(state.variable("handlers")).map { String(try Itf.int($0)) }
    var delivered: [String: [Frame]] = [:]
    for (id, frames) in try Itf.map(state.variable("delivered")) {
        delivered[String(try Itf.int(id))] = try Itf.list(frames).map { frame in
            Frame(
                body: try Itf.string(Itf.field(frame, "body")),
                state: try Itf.string(Itf.field(frame, "state")))
        }
    }
    return HandlersState(handlers: Set(ids), delivered: delivered)
}

@MainActor
private func realState(_ registry: DocumentRequestHandlers, _ log: [String: [Frame]]) throws -> HandlersState {
    let handlers: [String: Any] = try storedProperty("handlers", of: registry)
    return HandlersState(handlers: Set(handlers.keys), delivered: log)
}

@Test func theDocumentRequestHandlersTracesExist() {
    #expect(!traces.files.isEmpty, "\(traces.noTraces)")
}

@MainActor
@Test(arguments: traces.files)
func documentRequestHandlersFollowTheQuintTrace(_ file: String) throws {
    let states = try traces.states(of: file)
    let registry = DocumentRequestHandlers()
    var log: [String: [Frame]] = [:]
    let first = (real: try realState(registry, log), spec: try specState(states[0]))
    #expect(first.real == first.spec, "\(file), state 0")

    for state in states.dropFirst() {
        let clue = Comment(rawValue: "\(file), state \(state.index), after \(state.action)")
        let id = { String(try Itf.int(state.pick("id"))) }
        switch state.action {
        case "register":
            let request = String(try Itf.int(states[state.index - 1].variable("nextId")))
            log[request] = []
            registry.register(request) { body, frameState in
                log[request, default: []].append(Frame(body: body, state: frameState))
            }
        case "remove":
            registry.remove(try id())
        case "receive":
            registry.receive(
                id: try id(), body: try Itf.string(state.pick("body")),
                state: try Itf.string(state.pick("state")))
        case "failAll":
            registry.failAll(reason: try Itf.string(state.pick("reason")))
        default:
            Issue.record("\(clue.rawValue): unknown action")
        }
        let (real, spec) = (try realState(registry, log), try specState(state))
        #expect(real == spec, clue)
        #expect(registry.count == spec.handlers.count, clue)
    }
    try traces.recordReplay(of: file)
}
