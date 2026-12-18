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

@Test("The outline lists headings, cards, notes and transcript points in feed order #session-outline")
func outlineFollowsTheFeed() {
    let outline = SessionOutline.entries(for: feed(note))
    #expect(outline.map(\.kind) == [
        .heading, .transcript(time: "10:00"), .card("context"), .transcript(time: "10:04"), .note,
        .heading, .card("question"),
    ])
    #expect(outline.map(\.title) == [
        "Summary", "Welcome to the meeting.", "OCaml effects", "Still inside five minutes.",
        "Ask Sam about this", "Follow-ups", "Who decided?",
    ])
}

@Test("Each outline entry names a row of the feed, and no two name the same one #session-outline")
func outlineEntriesNameFeedRows() {
    let items = feed(note)
    let rows = Set(items.flatMap { item -> [String] in
        if case .transcript(let paragraphs) = item { [item.id] + paragraphs.map(\.scrollId) } else { [item.id] }
    })
    let ids = SessionOutline.entries(for: items).map(\.id)
    #expect(Set(ids).count == ids.count)
    #expect(rows.isSuperset(of: ids))
}

@Test("With the transcript hidden, the outline lists only the cards and notes #session-outline")
func outlineFollowsHideTranscript() {
    let outline = SessionOutline.entries(for: feed(note, hideTranscript: true))
    #expect(outline.map(\.title) == ["Summary", "OCaml effects", "Ask Sam about this", "Who decided?"])
}

@Test("The transcript has an entry where it starts again after a card, a note or a heading #session-outline")
func outlineListsEachStretchOfTranscript() {
    let outline = SessionOutline.entries(for: feed("""
        # Transcript

        - 10:00:00 Before the card.

        > **CONTEXT · One**
        >
        > Body.

        > **CONTEXT · Two**
        >
        > Body.

        - 10:00:10 After both cards.

        - 10:00:20 In the same stretch.

        > **NOTE**
        >
        > Mine

        - 10:00:30 After the note.

        # Later

        - 10:00:40 After the heading.
        """))
    #expect(outline.map(\.title) == [
        "Before the card.", "One", "Two", "After both cards.", "Mine", "After the note.", "Later", "After the heading.",
    ])
}

@Test("The five-minute points count from the last transcript entry #session-outline")
func outlinePointsCountFromTheStartOfTheStretch() {
    let outline = SessionOutline.entries(for: feed("""
        - 10:00:00 Start.

        > **CONTEXT · One**
        >
        > Body.

        - 10:04:00 Again.

        - 10:06:00 Two minutes on.

        - 10:09:00 Five minutes on.
        """))
    #expect(outline.map(\.title) == ["Start.", "One", "Again.", "Five minutes on."])
}

@Test("A stretch that begins with no time is listed at its first timed paragraph #session-outline")
func outlineStretchWaitsForATimedParagraph() {
    let items: [FeedItem] = [
        .transcript([FeedParagraph(id: "0", lines: [FeedLine(id: "0", text: "Start.")], time: "10:00")]),
        .note(id: "n", text: "Mine"),
        .transcript([
            FeedParagraph(id: "2", lines: [FeedLine(id: "2", text: "No time.")], time: nil),
            FeedParagraph(id: "3", lines: [FeedLine(id: "3", text: "Timed.")], time: "10:01"),
        ]),
    ]
    #expect(SessionOutline.entries(for: items).map(\.title) == ["Start.", "Mine", "Timed."])
}

@Test func outlineTranscriptPointsCrossMidnight() {
    let outline = SessionOutline.entries(for: feed("""
        - 23:58:00 Before.

        - 00:01:00 Three minutes on.

        - 00:03:00 Five minutes on.
        """))
    #expect(outline.map(\.title) == ["Before.", "Five minutes on."])
}

@Test func outlineSkipsUntimedParagraphs() {
    #expect(SessionOutline.entries(for: feed("Prose with no time.")).isEmpty)
}

@Test func outlineTitlesABlockquoteWithNoHeaderByItsFirstLine() {
    let outline = SessionOutline.entries(for: feed("> \n> A quotation.\n> More."))
    #expect(outline.map(\.title) == ["A quotation."])
}

@Test func outlineCutsALongTitle() {
    let outline = SessionOutline.entries(for: feed("- 10:00:00 " + String(repeating: "word ", count: 100)))
    #expect(outline.first.map { $0.title.count <= SessionOutline.titleLimit + 1 && $0.title.hasSuffix("…") } == true)
}

@Test("The title of a note shows no Markdown markers #session-outline", arguments: [
    ("**Decision:** see [the ticket](https://example.com/a/long/address)", "Decision: see the ticket"),
    ("- [ops](https://example.com) owns `deploy`", "ops owns deploy"),
    ("## Next steps", "Next steps"),
    ("```\nlet x = 1\n```", "let x = 1"),
])
func outlineTitlesANoteAsThePageShowsIt(source: String, title: String) {
    #expect(SessionOutline.entries(for: [.note(id: "n", text: source)]).map(\.title) == [title])
}

@Test func outlineKeepsACardTitleAsThePageShowsIt() {
    // The page shows a card's title as plain text, not as Markdown.
    let card = SavedCard.card(from: "**ANSWER · What does `*args` do?**\n\nBody.", id: "x")
    #expect(SessionOutline.entries(for: [.card(card)]).map(\.title) == ["What does `*args` do?"])
}

@Test func outlineIsASidebarOnlyInAWideWindow() {
    #expect(!SessionOutline.fitsBeside(windowWidth: 860))
    #expect(SessionOutline.fitsBeside(windowWidth: 1120))
}

@Test("In the recording window, each entry names a row of the lazy stack #session-outline-live")
func outlineOfTheLiveFeedNamesLazyRows() {
    // A lazy stack finds only its own rows, not a view inside a row that it
    // has not made yet.
    let start = Date(timeIntervalSince1970: 0)
    let lines = (0..<40).map {
        Utterance(time: start.addingTimeInterval(Double($0) * 30), source: .them, text: "line \($0)", latencyMs: 0)
    }
    let card = Card(
        id: "c1", created: start.addingTimeInterval(400), kind: "answer", title: "T", body: "…", state: "pending")
    let items = Feed.live(utterances: lines, cards: [card], notes: [])

    let outline = SessionOutline.entries(for: items)

    #expect(outline.map(\.title) == ["line 0", "line 10", "T", "line 14", "line 24", "line 34"])
    #expect(Set(items.map(\.id)).isSuperset(of: outline.map(\.id)))
}
