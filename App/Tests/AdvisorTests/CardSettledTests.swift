import Testing
import Foundation

@testable import Advisor

// A card that has completed once never falls back below that answer — not in
// the saved note while a follow-up or re-summarise is in flight (a quit or a
// window close writes the store as it stands), and not after one is cancelled
// or a re-summarise fails (code review 2026-10-06).

private let t0 = Date(timeIntervalSince1970: 1_000)

private func doneCard(kind: String = "answer", body: String) -> Card {
    var card = Card(id: "c1", created: t0, kind: kind, title: "Cedar", body: "…", state: "pending")
    card.apply(body: body, state: "done")
    return card
}

private func note(_ cards: [Card]) -> String {
    let u = Utterance(time: t0, source: .them, text: "what is Cedar", latencyMs: 0)
    return SessionMarkdown.inline(utterances: [u], cards: cards, started: t0, ended: nil)
}

private let followUp = SessionMarkdown.replyBody(base: "Our migration.", question: "Who owns it?", answer: "…")

/// A follow-up in flight keeps the answer in the note.
@Test func req_card_settled_note() {
    var card = doneCard(body: "Our migration.")
    card.apply(body: followUp, state: "streaming")

    let md = note([card])
    #expect(md.contains("> Our migration."))
    #expect(!md.contains("Who owns it?"))
}

@Test func cancellingAFollowUpRestoresTheAnswer() {
    for cancel in [{ (c: inout Card) in c.cancel() }, { (c: inout Card) in c.apply(body: nil, state: "cancelled") }] {
        var card = doneCard(body: "Our migration.")
        card.replying = true
        card.apply(body: followUp, state: "streaming")
        cancel(&card)

        #expect(card.state == "done")
        #expect(card.body == "Our migration.")
        #expect(!card.replying)
        #expect(note([card]).contains("> Our migration."))
    }
}

@Test func aFailedFollowUpKeepsItsThread() {
    // The sidecar's failed reply body already carries the original answer.
    var card = doneCard(body: "Our migration.")
    let failed = SessionMarkdown.replyBody(base: "Our migration.", question: "Who owns it?", answer: "failed: timed out")
    card.apply(body: followUp, state: "streaming")
    card.apply(body: failed, state: "failed")

    #expect(card.state == "failed")
    #expect(card.body == failed)
    #expect(note([card]).contains("Our migration."))
}

@Test func reSummarisingKeepsThePreviousSummaryInTheNote() {
    var card = doneCard(kind: "summary", body: "We agreed on Cedar.")
    card.apply(body: "…", state: "pending")

    #expect(SessionMarkdown.summaryText(in: [card]) == "We agreed on Cedar.")
    #expect(note([card]).contains("> We agreed on Cedar."))
}

/// A failed re-summarise keeps the previous summary and says so.
@Test func req_card_settled_summary() {
    var card = doneCard(kind: "summary", body: "We agreed on Cedar.")
    card.apply(body: "…", state: "pending")
    card.apply(body: "failed: timed out", state: "failed")

    #expect(card.body.hasPrefix("We agreed on Cedar."))
    #expect(card.body.contains("Couldn't update the summary"))
    #expect(card.body.contains("timed out"))
    #expect(card.state == "failed") // not researching: Summarise can run again
    // The note keeps the summary itself, without the failure line.
    #expect(SessionMarkdown.summaryText(in: [card]) == "We agreed on Cedar.")
    #expect(!note([card]).contains("Couldn't update"))
}

@Test func aCardThatNeverCompletedStaysOutOfTheNote() {
    var card = Card(id: "c1", created: t0, kind: "answer", title: "Cedar", body: "…", state: "pending")
    card.apply(body: "partial", state: "streaming")
    #expect(!note([card]).contains("partial"))
    card.cancel()
    #expect(card.state == "cancelled")
    #expect(!note([card]).contains("partial"))
}

@Test func aNewAnswerBecomesTheSettledOne() {
    var card = doneCard(body: "Our migration.")
    let answered = SessionMarkdown.replyBody(base: "Our migration.", question: "Who owns it?", answer: "Priya.")
    card.replying = true
    card.apply(body: answered, state: "done")
    #expect(!card.replying)
    card.apply(body: "…", state: "streaming")
    #expect(note([card]).contains("Priya."))
}

@Test func aReSummariseCutOffByASidecarCrashKeepsThePreviousSummary() {
    // A crash fails in-flight cards without a body of its own (issue #49).
    var card = doneCard(kind: "summary", body: "We agreed on Cedar.")
    card.apply(body: "…", state: "pending")
    card.apply(body: nil, state: "failed")

    #expect(card.body == "We agreed on Cedar.\n\n*Couldn't update the summary.*")
    #expect(SessionMarkdown.summaryText(in: [card]) == "We agreed on Cedar.")
}

@Test func aFailedReSummariseNamesTheSidecarsReason() {
    for (failure, reason) in [("failed: timed out", "timed out"), ("error: boom", "error: boom"),
                              ("no answer produced", "no answer produced")] {
        var card = doneCard(kind: "summary", body: "We agreed on Cedar.")
        card.apply(body: "…", state: "pending")
        card.apply(body: failure, state: "failed")
        #expect(card.body == "We agreed on Cedar.\n\n*Couldn't update the summary: \(reason)*")
    }
}

@MainActor
@Test func aCardMidFollowUpCountsAsExportableContent() {
    // An Ask-box card can be a session's only content.
    let store = TranscriptStore()
    var card = doneCard(kind: "query", body: "Our migration.")
    card.apply(body: followUp, state: "streaming")
    store.cards = [card]
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("advisor-export-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let writer = SessionWriter(store: store, resolveDirectory: { dir })
    writer.start()
    #expect(writer.hasExportContent)
}

/// A note typed before Listen is content, but there's no note file to export
/// until the session starts (issue #104), so Export stays off until then.
@MainActor
@Test func notesBeforeListenAreNotExportableUntilTheSessionStarts() {
    let store = TranscriptStore()
    store.addNote("Bob is the CFO", at: Date())
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("advisor-export-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let writer = SessionWriter(store: store, resolveDirectory: { dir })
    #expect(!writer.hasExportContent)
    writer.start()
    #expect(writer.hasExportContent)
}

@Test func aFailedReSummarisesReasonCannotBreakTheItalicLine() {
    var card = doneCard(kind: "summary", body: "We agreed on Cedar.")
    card.apply(body: "…", state: "pending")
    card.apply(body: "error: bad *glob*\n    at stack frame", state: "failed")
    #expect(card.body == "We agreed on Cedar.\n\n*Couldn't update the summary: error: bad glob*")
}

@Test func stopAndCloseThenTheSidecarsAcknowledgementKeepsTheAnswer() {
    // terminateAgents cancels locally; the sidecar then confirms with this frame.
    var card = doneCard(body: "Our migration.")
    card.apply(body: followUp, state: "streaming")
    card.cancel()
    card.apply(body: "cancelled", state: "cancelled")
    #expect(card.state == "done")
    #expect(card.body == "Our migration.")
}

/// A stream frame on its way at Stop and Close does not show the card as
/// researching again: it waits for the sidecar's terminal frame (CardFrames.qnt,
/// `localCancelStands`).
@Test func req_close_cancel_stands() {
    var card = Card(id: "c1", created: t0, kind: "answer", title: "Cedar", body: "…", state: "pending")
    card.apply(body: "Cedar is", state: "streaming")
    card.cancel()
    card.apply(body: "Cedar is our", state: "streaming")
    card.apply(body: "…", state: "pending", activity: "Reading example.com")

    #expect(card.state == "cancelled")
    #expect(!card.isResearching)
    #expect(card.body == "Cedar is")
    #expect(card.activity == nil)

    card.apply(body: "cancelled", state: "cancelled")
    #expect(card.state == "cancelled")
}

/// The same for a follow-up that Stop and Close cuts off: the answer stands.
@Test func aStreamFrameAfterStopAndCloseKeepsTheAnswer() {
    var card = doneCard(body: "Our migration.")
    card.replying = true
    card.apply(body: followUp, state: "streaming")
    card.cancel()
    card.apply(body: followUp + " Priya", state: "streaming")

    #expect(card.state == "done")
    #expect(card.body == "Our migration.")
    #expect(note([card]).contains("> Our migration."))
}

/// An answer that comes after Stop and Close is still kept, and the sidecar's
/// terminal frame ends the wait: the card then takes a new run's frames.
@Test func aTerminalFrameAfterStopAndCloseEndsTheWait() {
    var answered = Card(id: "c1", created: t0, kind: "answer", title: "Cedar", body: "…", state: "pending")
    answered.cancel()
    answered.apply(body: "Cedar is a migration.", state: "done")
    #expect(answered.state == "done")
    #expect(answered.body == "Cedar is a migration.")

    var summary = doneCard(kind: "summary", body: "We agreed on Cedar.")
    summary.apply(body: "…", state: "pending")
    summary.cancel()
    summary.apply(body: "cancelled", state: "cancelled")
    summary.apply(body: "…", state: "pending")  // Summarise again
    #expect(summary.state == "pending")
    summary.apply(body: "We agreed on Birch.", state: "streaming")
    #expect(summary.state == "streaming")
    #expect(summary.body == "We agreed on Birch.")
}

@Test func aFollowUpCutOffByASidecarCrashKeepsTheAnswer() {
    // A crash fails in-flight cards with no body of its own (issue #49).
    var card = doneCard(body: "Our migration.")
    card.replying = true
    card.apply(body: followUp, state: "streaming")
    card.apply(body: nil, state: "failed")
    #expect(card.state == "done") // the reply box comes back
    #expect(card.body == "Our migration.")
    #expect(!card.replying)
    #expect(!note([card]).contains("Who owns it?"))
}

@Test func aFailedReSummarisesReasonIsPlainTextOrNothing() {
    for (failure, expected) in [("failed: ", "."), ("error: **", ": error:"),
                                ("error: ENOENT /tmp/_x_/`f` [1]", ": error: ENOENT /tmp/x/f 1")] {
        var card = doneCard(kind: "summary", body: "We agreed on Cedar.")
        card.apply(body: "…", state: "pending")
        card.apply(body: failure, state: "failed")
        #expect(card.body == "We agreed on Cedar.\n\n*Couldn't update the summary\(expected)*", "\(failure)")
    }
}

/// Streaming changes a card's body several times a second. Only what the note
/// holds may trigger a rewrite, or every frame postpones the debounced write.
@Test func noteRewriteWaitsForSavedChanges() {
    var card = Card(id: "c1", created: t0, kind: "answer", title: "Cedar", body: "…", state: "pending")
    let none = Card.writerKey([card])
    card.apply(body: "Cedar is", state: "streaming", activity: "Thinking…")
    #expect(Card.writerKey([card]) == none)

    card.apply(body: "Our migration.", state: "done")
    let done = Card.writerKey([card])
    #expect(done != none)

    // A follow-up streaming in leaves the saved answer as it was.
    card.apply(body: followUp, state: "streaming")
    #expect(Card.writerKey([card]) == done)
    #expect(Card.writerKey([]) != done)
}
