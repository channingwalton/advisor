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

    let run = try await h.runId("summarise_live")
    h.services.stopAgents()
    #expect(await eventually { h.cancels() == [run] }, "\(h.cancels())")
    #expect(h.services.store.cards.first?.body == "The call settled on Cedar.", "the last summary stands")
}

/// The sidecar that held the requests has gone, so no card can come for them:
/// the "Wait" close must not wait for them until its backstop, and each one
/// shows as a failed card with the reason, as a refused question does.
@MainActor
@Test func req_lost_requests_fail_crash() async throws {
    let h = Harness()
    defer { h.close() }
    _ = try #require(h.services.sidecar.sendQuery("What is Cedar?"))
    #expect(await eventually { !h.child.children.isEmpty })
    for child in h.child.children { child.terminate() }
    #expect(await eventually { !h.services.agentsInFlight })
    let failed = try #require(h.services.store.cards.first)
    #expect(failed.title == "What is Cedar?")
    #expect(failed.state == "failed")
    #expect(failed.body.hasPrefix("failed: sidecar crashed"), "\(failed.body)")
}

@MainActor
@Test func req_lost_requests_fail_stop() async throws {
    let h = Harness()
    defer { h.close() }
    _ = try #require(h.services.sidecar.sendAction("factcheck", text: "100 a second", triggerId: "u1"))
    #expect(h.services.sidecar.sendSummariseLive(cardId: nil, transcript: "them: Cedar is the billing rewrite."))

    h.services.sidecar.stop()

    #expect(!h.services.agentsInFlight)
    let cards = h.services.store.cards.sorted { $0.kind < $1.kind }
    #expect(cards.map(\.kind) == ["factcheck", "summary"])
    #expect(cards.map(\.title) == ["100 a second", "Summary"])
    #expect(cards.first?.triggerId == "u1")
    #expect(cards.allSatisfy { $0.state == "failed" && $0.body == "failed: sidecar stopped" })
}

/// Listen after an authentication change replaces the sidecar, so a question
/// asked before Listen can no longer be answered (#104).
@MainActor
@Test func req_lost_requests_fail_auth() async throws {
    let store = TranscriptStore()
    let child = RecordingSidecarChild()
    var config = AdvisorConfig()
    let manager = child.manager(store: store, loadConfig: { config }, readKey: { _ in "sk-test" })
    defer {
        manager.stop()
        child.close()
    }
    manager.start()
    _ = try #require(manager.sendQuery("What is Cedar?"))

    config.authMode = "apiKey"
    manager.sendSessionStart("0F3B5C2A-7D1E-4F8A-9B6C-2E4D8A1F3C5B")

    #expect(!manager.isAwaitingCards)
    let failed = try #require(store.cards.first)
    #expect(failed.title == "What is Cedar?")
    #expect(failed.body == "failed: authentication changed — request cancelled")
}

/// Lost questions fail in the order they were asked, so the feed shows them so.
/// Twelve, so that an order taken from the ids passes only by a remote chance.
@MainActor
@Test func req_lost_requests_fail_order() async throws {
    let h = Harness()
    defer { h.close() }
    let asked = (1...12).map { "Question \($0)?" }
    for question in asked { _ = try #require(h.services.sidecar.sendQuery(question)) }

    h.services.sidecar.stop()

    #expect(h.services.store.cards.map(\.title) == asked)
}

/// Summarise is off from the send until the summary ends, also when its card
/// comes already failed (an agent that could not start). The close frees it
/// for the next window (#144).
@MainActor
@Test func req_summarise_free() async throws {
    let h = Harness()
    defer { h.close() }
    #expect(!h.services.summaryInFlight)
    #expect(h.services.sidecar.sendSummariseLive(cardId: nil, transcript: "them: Cedar is the billing rewrite."))
    #expect(h.services.summaryInFlight)
    #expect(await eventually { h.child.sent().contains { $0["type"] as? String == "summarise_live" } })
    let request = try #require(
        h.child.sent().first { $0["type"] as? String == "summarise_live" }?["id"] as? String)
    var failed = card("c1", request: request)
    failed["kind"] = "summary"
    failed["state"] = "failed"
    h.services.sidecar.handle(type: "card", failed)
    #expect(!h.services.summaryInFlight, "a summary that failed at the start frees Summarise")

    #expect(h.services.sidecar.sendSummariseLive(cardId: "c1", transcript: "them: Cedar is the billing rewrite."))
    #expect(h.services.summaryInFlight, "a re-summarise researches from the send")
    h.services.writer.start()
    await h.services.releaseRecording().value
    #expect(!h.services.summaryInFlight, "the close frees Summarise for the next window")
}

/// A card that still researches when the close clears the store can land
/// nowhere, so its agent is stopped.
@MainActor
@Test func req_close_cancels_research() async throws {
    let h = Harness()
    defer { h.close() }
    h.services.writer.start()
    h.services.store.cards = [
        Card(id: "c1", created: Date(), kind: "answer", title: "Cedar", body: "…", state: "pending"),
        Card(id: "c2", created: Date(), kind: "answer", title: "Owner", body: "Bob.", state: "done"),
    ]
    await h.services.releaseRecording().value
    // A marker after the close: the child records frames in the order they
    // are sent, so once it is there, every cancel of the close is there too.
    h.services.sidecar.sendAuto(true)
    #expect(await eventually { h.child.sent().contains { $0["type"] as? String == "config" } })
    #expect(h.cancels() == ["c1"], "only the card that still researches")
}

// SessionFlow: the original answer wins the race with Skip. Its acknowledgement
// can be delivered after the user has already started another turn.
private extension Harness {
    func update(_ id: String, _ state: String, _ body: String) {
        services.sidecar.handle(type: "card_update", ["id": id, "state": state, "body": body])
    }

    func skipBeforeAnswer(kind: String) {
        services.store.cards = [Card(id: "c1", created: Date(), kind: kind, title: "Cedar", body: "…", state: "pending")]
        services.sidecar.sendCancel("c1")
        update("c1", "done", "Original")
    }

    func reply(_ question: String) -> Bool {
        services.sidecar.submitReply(to: "c1", question: question, transcript: "")
    }

    func runId(_ type: String, number: Int = 1) async throws -> String {
        func frames() -> [[String: Any]] { child.sent().filter { $0["type"] as? String == type } }
        try #require(await eventually { frames().count >= number })
        return try #require(frames()[number - 1]["cardId"] as? String)
    }
}

@MainActor
@Test func req_card_run_lateSkipCannotUnlockReply() async throws {
    let h = Harness()
    defer { h.close() }
    h.skipBeforeAnswer(kind: "query")
    try #require(h.reply("Who?"))
    let first = try await h.runId("card_reply")
    #expect(first != "c1")
    h.update("c1", "cancelled", "cancelled")
    #expect(h.services.agentsInFlight)
    #expect(h.services.store.cards[0].replying)
    #expect(!h.reply("Too soon"))
    let answer = SessionMarkdown.replyBody(base: "Original", question: "Who?", answer: "Priya")
    h.update(first, "done", answer)
    try #require(h.reply("When?"))
    let second = try await h.runId("card_reply", number: 2)
    #expect(second != first)
    h.update(first, "cancelled", "cancelled")
    #expect(h.services.agentsInFlight)
    let final = SessionMarkdown.replyBody(base: answer, question: "When?", answer: "Monday")
    h.update(second, "done", final)
    #expect(h.services.store.cards.map(\.id) == ["c1"])
    #expect(h.services.store.cards.first?.persisted?.body == final)
    #expect(!h.services.agentsInFlight)
}

@MainActor
@Test func req_card_run_lateSkipCannotUndoClose() async throws {
    let h = Harness()
    defer { h.close() }
    h.skipBeforeAnswer(kind: "answer")
    try #require(h.reply("Who?"))
    let reply = try await h.runId("card_reply")
    h.services.stopAgents()
    #expect(await eventually { h.cancels() == ["c1", reply] })
    h.update("c1", "cancelled", "cancelled")
    h.update(reply, "pending", "…")
    #expect(!h.services.agentsInFlight)
    #expect(h.services.store.cards.first?.body == "Original")
    h.update(reply, "done", "Original and answer")
    #expect(h.services.store.cards.first?.persisted?.body == "Original and answer")
}

@MainActor
@Test func req_card_run_lateSkipCannotStopNewSummary() async throws {
    let h = Harness()
    defer { h.close() }
    h.skipBeforeAnswer(kind: "summary")
    try #require(h.services.sidecar.sendSummariseLive(cardId: "c1", transcript: "them: Cedar"))
    let next = try await h.runId("summarise_live")
    #expect(next != "c1")
    #expect(!h.services.sidecar.sendSummariseLive(cardId: "c1", transcript: "Busy"))
    h.update("c1", "cancelled", "cancelled")
    #expect(h.services.summaryInFlight)
    h.update(next, "done", "New summary")
    #expect(h.services.store.cards.map(\.id) == ["c1"])
    #expect(h.services.store.cards.first?.persisted?.body == "New summary")
    #expect(!h.services.summaryInFlight)
}

@MainActor
@Test func req_card_run_closeBlocksSummaryUntilItsOwnTerminalFrame() async throws {
    let h = Harness()
    defer { h.close() }
    h.skipBeforeAnswer(kind: "summary")
    try #require(h.services.sidecar.sendSummariseLive(cardId: "c1", transcript: "them: Cedar"))
    let next = try await h.runId("summarise_live")
    h.services.stopAgents()
    h.update("c1", "cancelled", "cancelled")
    #expect(!h.services.sidecar.sendSummariseLive(cardId: "c1", transcript: "Too late"))
    h.update(next, "cancelled", "cancelled")
    #expect(h.services.store.cards.first?.persisted?.body == "Original")
}

@MainActor
@Test func req_card_run_deleteCancelsTheReply() async throws {
    let h = Harness()
    defer { h.close() }
    h.skipBeforeAnswer(kind: "query")
    try #require(h.reply("Who?"))
    let reply = try await h.runId("card_reply")
    h.services.sidecar.deleteCard("c1")
    #expect(await eventually { h.cancels() == ["c1", reply] })
    h.update(reply, "done", "Too late")
    #expect(h.services.store.cards.isEmpty)
}

@MainActor
@Test func req_card_run_unsentReplyKeepsTheAnswer() {
    let h = Harness()
    defer { h.close() }
    h.skipBeforeAnswer(kind: "query")
    let before = h.services.store.cards
    h.services.sidecar.stop()
    #expect(!h.reply("Who?"))
    #expect(h.services.store.cards == before)
}
