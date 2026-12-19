import Foundation
import Testing

@testable import Advisor

// Replays the traces of quint/DocumentRequestHandlers.qnt on the real
// DocumentRequestHandlers. Each registered handler writes the frames that it
// gets to a log. Compare the surviving captures, count and deliveries with
// the open requests and delivery history of the spec. A spec request id
// `n` is the request id "n".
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
    let ids = try Itf.map(state.variable("status")).compactMap { id, status -> String? in
        guard try Itf.variant(status).tag == "Open" else { return nil }
        return String(try Itf.int(id))
    }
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

// Only the registered closure retains this object, just as it would a view.
private final class Capture {
    let request: String
    init(_ request: String) { self.request = request }
}

private struct Probe {
    weak var capture: Capture?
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
    var probes: [Probe] = []
    func realState() -> HandlersState {
        HandlersState(handlers: Set(probes.compactMap { $0.capture?.request }), delivered: log)
    }
    let first = (real: realState(), spec: try specState(states[0]))
    #expect(first.real == first.spec, "\(file), state 0")
    #expect(registry.count == 0)

    for state in states.dropFirst() {
        let clue = Comment(rawValue: "\(file), state \(state.index), after \(state.action)")
        let id = { String(try Itf.int(state.pick("id"))) }
        switch state.action {
        case "register":
            let request = String(try Itf.int(states[state.index - 1].variable("nextId")))
            log[request] = []
            let capture = Capture(request)
            probes.append(Probe(capture: capture))
            registry.register(request) { body, frameState in
                log[capture.request, default: []].append(Frame(body: body, state: frameState))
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
        let (real, spec) = (realState(), try specState(state))
        #expect(real == spec, clue)
        #expect(registry.count == spec.handlers.count, clue)
    }
    try traces.recordReplay(of: file)
}
