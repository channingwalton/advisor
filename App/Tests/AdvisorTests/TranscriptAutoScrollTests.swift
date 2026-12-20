import CoreGraphics
import Foundation
import Testing

@testable import Advisor

private func viewport(
    visibleBottom: CGFloat,
    contentHeight: CGFloat = 1_000,
    containerHeight: CGFloat = 500
) -> TranscriptViewport {
    TranscriptViewport(
        visibleBottom: visibleBottom,
        contentHeight: contentHeight,
        containerHeight: containerHeight)
}

@Test func transcriptAutoScrollFollowsNewContentInitially() {
    #expect(TranscriptAutoScroll().followsTail)
}

@Test func transcriptAutoScrollStopsWhenViewportMovesUp() {
    var state = TranscriptAutoScroll()

    state.viewportChanged(
        from: viewport(visibleBottom: 1_000),
        to: viewport(visibleBottom: 900))

    #expect(!state.followsTail)
}

@Test func transcriptAutoScrollAccumulatesFractionalTrackpadMovement() {
    var state = TranscriptAutoScroll()
    let positions: [CGFloat] = stride(from: 1_000.0, through: 975.2, by: -0.4).map { $0 }

    for (previous, current) in zip(positions, positions.dropFirst()) {
        state.viewportChanged(
            from: viewport(visibleBottom: previous),
            to: viewport(visibleBottom: current))
    }

    #expect(!state.followsTail)
}

@Test func transcriptAutoScrollStaysOffUntilViewportNearsBottom() {
    var state = TranscriptAutoScroll()
    state.viewportChanged(
        from: viewport(visibleBottom: 1_000),
        to: viewport(visibleBottom: 900))

    state.viewportChanged(
        from: viewport(visibleBottom: 900),
        to: viewport(visibleBottom: 950))

    #expect(!state.followsTail)
}

@Test func transcriptAutoScrollResumesWithinOneLineOfBottom() {
    var state = TranscriptAutoScroll()
    state.viewportChanged(
        from: viewport(visibleBottom: 1_000),
        to: viewport(visibleBottom: 900))

    state.viewportChanged(
        from: viewport(visibleBottom: 900),
        to: viewport(visibleBottom: 976))

    #expect(state.followsTail)
}

@Test func transcriptAutoScrollDisablesAgainWhenGestureReversesFromBottom() {
    var state = TranscriptAutoScroll()
    state.viewportChanged(
        from: viewport(visibleBottom: 1_000),
        to: viewport(visibleBottom: 900))
    state.viewportChanged(
        from: viewport(visibleBottom: 900),
        to: viewport(visibleBottom: 980))

    state.viewportChanged(
        from: viewport(visibleBottom: 980),
        to: viewport(visibleBottom: 940))

    #expect(!state.followsTail)
}

@Test func transcriptContentGrowthAloneDoesNotDisableFollowing() {
    var state = TranscriptAutoScroll()

    state.viewportChanged(
        from: viewport(visibleBottom: 1_000, contentHeight: 1_000),
        to: viewport(visibleBottom: 1_000, contentHeight: 1_100))

    #expect(state.followsTail)
}

@Test func transcriptContentGrowthAfterReturningToBottomKeepsFollowing() {
    var state = TranscriptAutoScroll()
    state.viewportChanged(
        from: viewport(visibleBottom: 1_000),
        to: viewport(visibleBottom: 900))
    state.viewportChanged(
        from: viewport(visibleBottom: 900),
        to: viewport(visibleBottom: 980))

    state.viewportChanged(
        from: viewport(visibleBottom: 980, contentHeight: 1_000),
        to: viewport(visibleBottom: 980, contentHeight: 1_100))

    #expect(state.followsTail)
}

@Test func transcriptContainerResizeDoesNotCountAsUserScroll() {
    var state = TranscriptAutoScroll()

    state.viewportChanged(
        from: viewport(visibleBottom: 1_000, containerHeight: 500),
        to: viewport(visibleBottom: 900, containerHeight: 400))

    #expect(state.followsTail)
}

@Test func transcriptAutoScrollUsesOneLineBottomTolerance() {
    #expect(viewport(visibleBottom: 976).isAtBottom)
    #expect(!viewport(visibleBottom: 975.5).isAtBottom)
}

// Issue #109: a card that streams in place grows the feed, but adds no line
// or card. The trigger to follow the tail must change with it.
private func card(_ body: String, id: String = "c1", state: String = "streaming", activity: String? = nil) -> Card {
    Card(id: id, created: Date(timeIntervalSince1970: 0), kind: "answer", title: "T", body: body,
         state: state, activity: activity)
}

private let someLines = (0..<3).map { _ in Utterance(time: Date(), source: .them, text: "line", latencyMs: 0) }

private func content(
    cards: [Card] = [], lines: [Utterance] = someLines, notes: Int = 0
) -> TranscriptAutoScroll.Content {
    TranscriptAutoScroll.Content(
        utterances: lines,
        notes: (0..<notes).map { _ in EditorialNote(id: UUID(), time: Date(), text: "note") },
        cards: cards)
}

@Test func feedContentChangesWhenACardStreamsInPlace() {
    #expect(content(cards: [card("The answer")]) != content(cards: [card("The answer grows")]))
    #expect(content(cards: [card("abc")]) != content(cards: [card("xyz")]), "same length, other text")
}

@Test func feedContentChangesWithNewItemsAndCardProgress() {
    let base = content(cards: [card("A")], notes: 1)
    #expect(base == content(cards: [card("A")], notes: 1))
    #expect(base != content(cards: [card("A")], lines: someLines + someLines.prefix(1), notes: 1))
    #expect(base != content(cards: [card("A")], notes: 2))
    #expect(base != content(cards: [card("A"), card("B", id: "c2")], notes: 1))
    #expect(base != content(cards: [card("A", id: "c2")], notes: 1), "another card, same text")
    #expect(base != content(cards: [card("A", state: "done")], notes: 1))
    #expect(base != content(cards: [card("A", activity: "Searching")], notes: 1))
}

@Test func feedContentChangesWhenEchoDedupSwapsALine() {
    // Echo dedup removes a mic line and adds the system-audio line in one update.
    let swapped = Array(someLines.dropLast()) + [Utterance(time: Date(), source: .them, text: "echo", latencyMs: 0)]
    #expect(content(lines: someLines) != content(lines: swapped))
}

@Test func feedContentIgnoresWhatTheUserChangesOnACard() {
    var factCheck = card("A")
    factCheck.isExpanded = false
    let collapsed = content(cards: [factCheck])
    factCheck.isExpanded = true
    #expect(content(cards: [factCheck]) == collapsed, "an expand")
    factCheck.replying = true
    #expect(content(cards: [factCheck]) == collapsed, "the reply flag")
}

@Test func aContentChangeScrollsOnlyWhileFollowingAndNotWhileTyping() {
    var state = TranscriptAutoScroll()
    let following = state.contentChanged(editingText: false)
    let typing = state.contentChanged(editingText: true)
    state.viewportChanged(from: viewport(visibleBottom: 1_000), to: viewport(visibleBottom: 900))
    let scrolledUp = state.contentChanged(editingText: false)
    #expect(following)
    #expect(!typing)
    #expect(!scrolledUp)
}

// Issue #175: a scroll up of a few points stops the follow, but the view still
// looks as if it is at the bottom. When the scroll ends there, the feed
// follows again.
@Test func aScrollThatEndsWithinAFewPointsOfTheBottomFollowsAgain() {
    var state = TranscriptAutoScroll()
    state.viewportChanged(from: viewport(visibleBottom: 1_000), to: viewport(visibleBottom: 997))
    #expect(!state.followsTail)

    state.scrollEnded(at: viewport(visibleBottom: 997))

    #expect(state.followsTail)
}

// Review of #175: each wheel event ends a scroll. A notch up (a line is 10 pt)
// that restarted the follow would be undone by the next change, as in #109.
@Test func aWheelNotchUpStaysOffAlsoWithinTheTolerance() {
    var state = TranscriptAutoScroll()
    state.viewportChanged(from: viewport(visibleBottom: 1_000), to: viewport(visibleBottom: 990))

    state.scrollEnded(at: viewport(visibleBottom: 990))

    #expect(viewport(visibleBottom: 990).isAtBottom)
    #expect(!state.followsTail)
}

@Test func aScrollThatEndsAwayFromTheBottomStaysOff() {
    var state = TranscriptAutoScroll()
    state.viewportChanged(from: viewport(visibleBottom: 1_000), to: viewport(visibleBottom: 960))

    state.scrollEnded(at: viewport(visibleBottom: 960))

    #expect(!state.followsTail)
}

@Test func contentThatGrewDuringTheScrollDecidesWhereItEnds() {
    // A slow scroll up while cards stream (issue #109): the content grows below
    // the view, so the scroll ends more than one line from the bottom.
    var state = TranscriptAutoScroll()
    state.viewportChanged(from: viewport(visibleBottom: 1_000), to: viewport(visibleBottom: 997))
    state.viewportChanged(
        from: viewport(visibleBottom: 997),
        to: viewport(visibleBottom: 997, contentHeight: 1_030))

    state.scrollEnded(at: viewport(visibleBottom: 997, contentHeight: 1_030))

    #expect(!state.followsTail)
}

// Issue #175: the recording window keeps its state across a close. A feed that
// stopped following stayed stopped in the next session, whose content first
// fits in the window, so no scroll could start it again.
@Test func aFeedWhoseContentFitsInTheWindowFollows() {
    var state = TranscriptAutoScroll()
    state.viewportChanged(from: viewport(visibleBottom: 1_000), to: viewport(visibleBottom: 700))
    #expect(!state.followsTail)

    state.viewportChanged(
        from: viewport(visibleBottom: 700),
        to: viewport(visibleBottom: 500, contentHeight: 136))

    #expect(state.followsTail)
}

// Issue #175: the interim line grows below the view while a person speaks.
@Test func anInterimChangeScrollsOnlyAFollowingFeedWhileTheUserDoesNotType() {
    var state = TranscriptAutoScroll()
    #expect(state.scrollsToBottom(editingText: false))
    #expect(!state.scrollsToBottom(editingText: true))
    state.viewportChanged(from: viewport(visibleBottom: 1_000), to: viewport(visibleBottom: 900))
    #expect(!state.scrollsToBottom(editingText: false))
}

@Test func anOpenedCardHoldsTheInterimLineUntilTheNextContentChange() {
    var state = TranscriptAutoScroll()

    state.cardToggled()

    #expect(state.interimHeld)
    #expect(!state.scrollsToBottom(editingText: false), "the interim line does not move the card")
    #expect(state.followsTail)
    let scrolled = state.contentChanged(editingText: false)
    #expect(scrolled, "new content scrolls as before")
    #expect(!state.interimHeld)
    #expect(state.scrollsToBottom(editingText: false))
}

// Review of #175: after an expand, a user who scrolls back to the bottom wants
// the interim line to follow again.
@Test func aViewAtTheBottomAgainEndsTheHold() {
    var state = TranscriptAutoScroll()
    state.cardToggled()
    state.viewportChanged(
        from: viewport(visibleBottom: 1_000),
        to: viewport(visibleBottom: 1_000, contentHeight: 1_300))
    #expect(state.interimHeld, "the expand moved the bottom away")

    state.viewportChanged(
        from: viewport(visibleBottom: 1_000, contentHeight: 1_300),
        to: viewport(visibleBottom: 1_300, contentHeight: 1_300))

    #expect(!state.interimHeld)
    #expect(state.scrollsToBottom(editingText: false))
}

@Test func aCollapseAtTheBottomHoldsNothing() {
    var state = TranscriptAutoScroll()
    state.cardToggled()

    state.viewportChanged(
        from: viewport(visibleBottom: 1_000),
        to: viewport(visibleBottom: 1_000, contentHeight: 900))

    #expect(!state.interimHeld)
}

@Test func aContentChangeWhileTypingAlsoEndsTheHold() {
    var state = TranscriptAutoScroll()
    state.cardToggled()

    let scrolled = state.contentChanged(editingText: true)

    #expect(!scrolled)
    #expect(!state.interimHeld)
}

// Issue #176: a jump to an entry of the Cards list. The lazy stack can correct its
// height in the same report, which does not read as a scroll.
@Test("A jump to an entry of the Cards list stops the follow #session-cards-live")
func aJumpToAnEntryOfTheCardsListStopsTheFollow() {
    var state = TranscriptAutoScroll()

    state.jumped(from: viewport(visibleBottom: 1_000))
    state.viewportChanged(
        from: viewport(visibleBottom: 1_000), to: viewport(visibleBottom: 700, contentHeight: 1_100))

    #expect(!state.followsTail)
    let scrolls = state.contentChanged(editingText: false)
    #expect(!scrolls, "the next line leaves the entry in place")
}

@Test func aJumpDownToAnEntryOnTheLastPageStaysUntilAScrollEndsAtTheBottom() {
    var state = TranscriptAutoScroll()
    state.viewportChanged(from: viewport(visibleBottom: 1_000), to: viewport(visibleBottom: 700))

    state.jumped(from: viewport(visibleBottom: 700))
    state.viewportChanged(from: viewport(visibleBottom: 700), to: viewport(visibleBottom: 1_000))
    #expect(!state.followsTail)

    state.scrollBegan()
    state.scrollEnded(at: viewport(visibleBottom: 1_000))

    #expect(state.followsTail)
}

// Review of #176: a status line makes the feed shorter for a time.
@Test func aResizeAfterAJumpDoesNotStartTheFollow() {
    var state = TranscriptAutoScroll()
    state.jumped(from: viewport(visibleBottom: 1_000))

    state.viewportChanged(
        from: viewport(visibleBottom: 1_000), to: viewport(visibleBottom: 970, containerHeight: 470))
    state.viewportChanged(
        from: viewport(visibleBottom: 970, containerHeight: 470), to: viewport(visibleBottom: 1_000))

    #expect(!state.followsTail)
}

// Review of #176: a card streams while the user scrolls down to the bottom.
@Test func aUserScrollToTheBottomFollowsAlsoWhenTheHeightChanges() {
    var state = TranscriptAutoScroll()
    state.viewportChanged(from: viewport(visibleBottom: 1_000), to: viewport(visibleBottom: 900))

    state.viewportChanged(
        from: viewport(visibleBottom: 900), to: viewport(visibleBottom: 1_005, contentHeight: 1_020))

    #expect(state.followsTail)
}

// Review of #176: a drag of a text selection past the edge scrolls the feed with
// no scroll phase (seen in the dev build).
@Test func aSelectionThatScrollsToTheBottomFollowsAgain() {
    var state = TranscriptAutoScroll()
    state.viewportChanged(from: viewport(visibleBottom: 1_000), to: viewport(visibleBottom: 900))

    state.viewportChanged(from: viewport(visibleBottom: 900), to: viewport(visibleBottom: 1_000))

    #expect(state.followsTail)
}

@Test func aScrollAfterAJumpEndsItsHold() {
    var state = TranscriptAutoScroll()
    state.jumped(from: viewport(visibleBottom: 700))
    #expect(state.readsEntry)

    state.scrollBegan()
    state.viewportChanged(from: viewport(visibleBottom: 700), to: viewport(visibleBottom: 1_000))

    #expect(!state.readsEntry)
    #expect(state.followsTail)
}

// A jump can stop a scroll that still moves, which then ends at the bottom.
@Test func theEndOfAScrollThatAJumpStoppedDoesNotStartTheFollow() {
    var state = TranscriptAutoScroll()
    state.jumped(from: viewport(visibleBottom: 900))

    state.scrollEnded(at: viewport(visibleBottom: 1_000))

    #expect(!state.followsTail)
}

// Seen in the dev build: after a jump to the last page, a new line makes the
// lazy stack correct its height and move the view in one report.
@Test func aLayoutChangeThatMovesTheViewToTheBottomIsNoUserScroll() {
    var state = TranscriptAutoScroll()
    state.jumped(from: viewport(visibleBottom: 20_247, contentHeight: 20_247))

    state.viewportChanged(
        from: viewport(visibleBottom: 20_247, contentHeight: 20_326),
        to: viewport(visibleBottom: 20_274, contentHeight: 20_274))

    #expect(!state.followsTail)
}

@Test func aJumpInAFeedThatFitsKeepsTheFollow() {
    var state = TranscriptAutoScroll()

    state.jumped(from: viewport(visibleBottom: 500, contentHeight: 300))

    #expect(state.followsTail)
}

// Issue #109: while cards stream, each update scrolls a following feed back to
// the bottom. A slow scroll up that stays within the tolerance must still stop
// the follow, or the user can never leave the tail.
@Test func aSmallScrollUpWithinTheToleranceStopsTheFollow() {
    var state = TranscriptAutoScroll()

    state.viewportChanged(
        from: viewport(visibleBottom: 1_000),
        to: viewport(visibleBottom: 997))

    #expect(!state.followsTail)
}

@Test func aCardThatShrinksAtTheBottomKeepsTheFollow() {
    var state = TranscriptAutoScroll()

    state.viewportChanged(
        from: viewport(visibleBottom: 1_000, contentHeight: 1_000),
        to: viewport(visibleBottom: 960, contentHeight: 960))

    #expect(state.followsTail)
}

@Test func aLayoutChangeThatMovesTheViewUpIsNoUserScroll() {
    var state = TranscriptAutoScroll()

    state.viewportChanged(
        from: viewport(visibleBottom: 1_000, contentHeight: 1_100),
        to: viewport(visibleBottom: 950, contentHeight: 1_060))

    #expect(state.followsTail)
}

@Test func aShrinkThatTheScrollViewClampsInALaterUpdateKeepsTheFollow() {
    // Seen in the dev build: the content gets shorter first, then the visible
    // bottom moves to the new end in the next update.
    var state = TranscriptAutoScroll()

    state.viewportChanged(
        from: viewport(visibleBottom: 1_277, contentHeight: 1_277),
        to: viewport(visibleBottom: 1_277, contentHeight: 1_178))
    state.viewportChanged(
        from: viewport(visibleBottom: 1_277, contentHeight: 1_178),
        to: viewport(visibleBottom: 1_178, contentHeight: 1_178))

    #expect(state.followsTail)
}

@Test func growthNearTheBottomAfterAScrollUpDoesNotStartTheFollowAgain() {
    var state = TranscriptAutoScroll()
    state.viewportChanged(
        from: viewport(visibleBottom: 1_000, contentHeight: 1_000),
        to: viewport(visibleBottom: 997, contentHeight: 1_000))

    state.viewportChanged(
        from: viewport(visibleBottom: 997, contentHeight: 1_000),
        to: viewport(visibleBottom: 997, contentHeight: 1_010))

    #expect(!state.followsTail)
}
