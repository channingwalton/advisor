import Foundation
import Testing

@testable import Advisor

/// The displayed feed of a saved note, as the Sessions detail builds it.
private func feed(_ body: String, hideTranscript: Bool = false) -> [FeedItem] {
    let timed = TranscriptDoc.timedBlocks(from: body)
    return Feed.grouped(
        Feed.saved(blocks: timed.map(\.block), times: timed.map(\.time), lines: timed.map(\.texts)),
        hideTranscript: hideTranscript)
}

private let note = """
# Summary

> **SUMMARY**
>
> We chose OCaml.

# Transcript

- 10:00:00 Welcome to the meeting.

- 10:00:30 A remark in the first minutes.

> **CONTEXT · OCaml effects**
>
> Handlers.

- 10:04:00 Still inside five minutes.

- 10:05:10 The second topic starts.

> **NOTE**
>
> Ask Sam about this
> tomorrow.

# Follow-ups

> **Q · Who decided?**
>
> Ada did.
>
> _Asked 11:00:00 · 2026-06-18_
"""

@Test("The list holds the cards and notes in feed order, and no headings or transcript #session-cards")
func cardsFollowTheFeed() {
    let entries = SessionCards.entries(for: feed(note))
    #expect(entries.map(\.kind) == [.card("summary"), .card("context"), .note, .card("question")])
    #expect(entries.map(\.title) == ["Summary", "OCaml effects", "Ask Sam about this", "Who decided?"])
}

@Test("Each entry names a row of the feed, and no two name the same one #session-cards")
func cardEntriesNameFeedRows() {
    let items = feed(note)
    let ids = SessionCards.entries(for: items).map(\.id)
    #expect(Set(ids).count == ids.count)
    #expect(Set(items.map(\.id)).isSuperset(of: ids))
}

@Test("The list is the same with the transcript hidden #session-cards")
func cardsIgnoreHideTranscript() {
    #expect(SessionCards.entries(for: feed(note, hideTranscript: true)) == SessionCards.entries(for: feed(note)))
}

@Test("A session with no card or note has an empty list #session-cards")
func cardsAreEmptyWithOnlyTranscript() {
    #expect(SessionCards.entries(for: feed("# Transcript\n\n- 10:00:00 Only speech.")).isEmpty)
}

@Test func cardsTitleABlockquoteWithNoHeaderByItsFirstLine() {
    let entries = SessionCards.entries(for: feed("> \n> A quotation.\n> More."))
    #expect(entries.map(\.title) == ["A quotation."])
}

@Test func cardsCutALongTitle() {
    let long = String(repeating: "word ", count: 100)
    let entries = SessionCards.entries(for: [.note(id: "n", text: long)])
    #expect(entries.first.map { $0.title.count <= SessionCards.titleLimit + 1 && $0.title.hasSuffix("…") } == true)
}

@Test("The title of a note shows no Markdown markers #session-cards", arguments: [
    ("**Decision:** see [the ticket](https://example.com/a/long/address)", "Decision: see the ticket"),
    ("- [ops](https://example.com) owns `deploy`", "ops owns deploy"),
    ("## Next steps", "Next steps"),
    ("```\nlet x = 1\n```", "let x = 1"),
])
func cardsTitleANoteAsThePageShowsIt(source: String, title: String) {
    #expect(SessionCards.entries(for: [.note(id: "n", text: source)]).map(\.title) == [title])
}

@Test func cardsKeepACardTitleAsThePageShowsIt() {
    // The page shows a card's title as plain text, not as Markdown.
    let card = SavedCard.card(from: "**ANSWER · What does `*args` do?**\n\nBody.", id: "x")
    #expect(SessionCards.entries(for: [.card(card)]).map(\.title) == ["What does `*args` do?"])
}

@Test func cardsAreASidebarOnlyInAWideWindow() {
    #expect(!SessionCards.fitsBeside(windowWidth: 860))
    #expect(SessionCards.fitsBeside(windowWidth: 1120))
}

@Test("In the recording window, each entry names a row of the lazy stack #session-cards-live")
func cardsOfTheLiveFeedNameLazyRows() {
    // A lazy stack finds only its own rows, not a view inside a row that it
    // has not made yet.
    let start = Date(timeIntervalSince1970: 0)
    let lines = (0..<40).map {
        Utterance(time: start.addingTimeInterval(Double($0) * 30), source: .them, text: "line \($0)", latencyMs: 0)
    }
    let card = Card(
        id: "c1", created: start.addingTimeInterval(400), kind: "answer", title: "T", body: "…", state: "pending")
    let later = EditorialNote(id: UUID(), time: start.addingTimeInterval(900), text: "Mine")
    let items = Feed.live(utterances: lines, cards: [card], notes: [later])

    let entries = SessionCards.entries(for: items)

    #expect(entries.map(\.title) == ["T", "Mine"])
    #expect(Set(items.map(\.id)).isSuperset(of: entries.map(\.id)))
}
