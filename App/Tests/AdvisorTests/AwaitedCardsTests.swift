import Foundation
import Testing

@testable import Advisor

// An Ask or a Summarise whose card has not come yet, at the close (code review
// 2026-11-29). The close guard counts it as agent work, Stop and Close stops
// it, and a card that belongs to a closed recording never enters the next one.

/// AppServices over a recording shell child, with its own session folder.
@MainActor
private final class Harness {
    let root: URL
    let child = RecordingSidecarChild()
    let services: AppServices

    init() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("advisor-awaited-\(UUID())")
        let child = child
        self.root = root
        services = AppServices(resolveDirectory: { root }, makeSidecar: { child.manager(store: $0) })
        services.sidecar.start()
    }

    /// The card ids that the app has asked the sidecar to cancel.
    func cancels() -> [String] {
        child.sent().filter { $0["type"] as? String == "cancel" }.compactMap { $0["cardId"] as? String }
    }

    func close() {
        services.sidecar.stop()
        child.close()
        try? FileManager.default.removeItem(at: root)
    }
}

/// A new card frame; `request` is absent on an automatic card.
private func card(_ id: String, request: String?) -> [String: Any] {
    var frame: [String: Any] = [
        "type": "card", "id": id, "kind": "query", "title": "Cedar", "body": "…", "state": "pending",
    ]
    if let request { frame["request"] = request }
    return frame
}

/// Polls `condition` every 10 ms, for up to 2 s.
@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<200 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@MainActor
@Test func req_close_awaited_cards_count() async throws {
    let h = Harness()
    defer { h.close() }
    let ask = try #require(h.services.sidecar.sendQuery("What is Cedar?"))
    #expect(h.services.agentsInFlight, "an Ask with no card yet is agent work")
    h.services.sidecar.handle(type: "card", card("c1", request: ask))
    #expect(h.services.agentsInFlight, "its card researches")
    h.services.sidecar.handle(
        type: "card_update", ["type": "card_update", "id": "c1", "body": "The billing rewrite.", "state": "done"])
    #expect(!h.services.agentsInFlight)

    #expect(h.services.sidecar.sendSummariseLive(cardId: nil, transcript: "them: Cedar is the billing rewrite."))
    #expect(h.services.agentsInFlight, "a new summary with no card yet is agent work")
}

@MainActor
@Test func req_close_awaited_cards_refused() async throws {
    let h = Harness()
    defer { h.close() }
    h.services.writer.start()
    h.services.sidecar.sendSessionStart("0F3B5C2A-7D1E-4F8A-9B6C-2E4D8A1F3C5B")
    let old = try #require(h.services.sidecar.sendQuery("What is Cedar?"))
    await h.services.releaseRecording().value
    #expect(!h.services.agentsInFlight, "the closed recording's requests are forgotten")

    h.services.sidecar.handle(type: "card", card("c1", request: old))
    h.services.sidecar.handle(type: "card", card("c2", request: nil)) // automatic, of the closed session
    #expect(h.services.store.cards.isEmpty)
    #expect(await eventually { h.cancels().sorted() == ["c1", "c2"] }, "\(h.cancels())")

    // The next window: a question asked before Listen keeps its card (#104).
    let next = try #require(h.services.sidecar.sendQuery("Who owns it?"))
    h.services.sidecar.handle(type: "card", card("c3", request: next))
    _ = h.services.store.beginSession()
    #expect(h.services.store.cards.map(\.id) == ["c3"])
}

@MainActor
@Test func req_close_awaited_cards_stop() async throws {
    let h = Harness()
    defer { h.close() }
    let first = try #require(h.services.sidecar.sendQuery("What is Cedar?"))
    let second = try #require(h.services.sidecar.sendQuery("Who owns it?"))
    h.services.sidecar.handle(type: "card", card("c1", request: first))

    h.services.stopAgents()

    #expect(!h.services.agentsInFlight)
    #expect(h.services.store.cards.map(\.state) == ["cancelled"])
    h.services.sidecar.handle(type: "card", card("c2", request: second))
    #expect(h.services.store.cards.map(\.id) == ["c1"], "the abandoned request's card is refused")
    #expect(await eventually { h.cancels().sorted() == ["c1", "c2"] }, "\(h.cancels())")
}

/// A re-summarise updates the summary card in place, so no new card comes for
/// it. The card researches from the send, as the sidecar's first frame will
/// say, so the close guard counts it and Stop and Close cancels it.
@MainActor
@Test func req_close_awaited_cards_resummarise() async throws {
    let h = Harness()
    defer { h.close() }
    var summary = Card(id: "c1", created: Date(), kind: "summary", title: "Summary", body: "…", state: "pending")
    summary.apply(body: "The call settled on Cedar.", state: "done")
    h.services.store.cards = [summary]
    #expect(!h.services.agentsInFlight)

    #expect(h.services.sidecar.sendSummariseLive(cardId: "c1", transcript: "them: Cedar is the billing rewrite."))
    #expect(h.services.agentsInFlight, "a re-summarise is agent work before its first frame comes")

    h.services.stopAgents()
    #expect(await eventually { h.cancels() == ["c1"] }, "\(h.cancels())")
    #expect(h.services.store.cards.first?.body == "The call settled on Cedar.", "the last summary stands")
}

/// The sidecar that held the requests has gone, so no card can come for them:
/// the "Wait" close must not wait for them until its backstop.
@MainActor
@Test func aCrashedSidecarsRequestsAreNotAwaited() async throws {
    let h = Harness()
    defer { h.close() }
    _ = try #require(h.services.sidecar.sendQuery("What is Cedar?"))
    #expect(await eventually { !h.child.children.isEmpty })
    for child in h.child.children { child.terminate() }
    #expect(await eventually { !h.services.agentsInFlight })
}
