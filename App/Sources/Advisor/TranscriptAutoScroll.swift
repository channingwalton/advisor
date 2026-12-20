import CoreGraphics
import Foundation

struct TranscriptViewport: Equatable {
    let visibleBottom: CGFloat
    let contentHeight: CGFloat
    let containerHeight: CGFloat

    var isAtBottom: Bool {
        visibleBottom >= contentHeight - TranscriptAutoScroll.bottomTolerance
    }

    /// Within a few points of the bottom: a distance that an accidental touch
    /// can scroll, but not a wheel notch.
    var restsAtBottom: Bool {
        visibleBottom >= contentHeight - TranscriptAutoScroll.restTolerance
    }

    /// The whole content shows, so nothing can scroll.
    var fits: Bool { contentHeight <= containerHeight }

    /// A user scroll up: the visible bottom moves up while the container and
    /// the content keep their sizes. A layout change, such as a card that gets
    /// shorter at the bottom, changes the content size (issue #109). The scroll
    /// view then clamps the visible bottom to the new end in a later update,
    /// from a visible bottom past the end of the content, where a user scroll
    /// does not start.
    func movedAway(from previous: TranscriptViewport) -> Bool {
        containerHeight == previous.containerHeight
            && contentHeight == previous.contentHeight
            && previous.visibleBottom <= previous.contentHeight
            && visibleBottom < previous.visibleBottom
    }
}

struct TranscriptAutoScroll {
    /// Roughly one rendered transcript line. This avoids making users land on a
    /// fractional-pixel exact bottom before tail-following resumes.
    static let bottomTolerance: CGFloat = 24

    /// Less than one wheel line (AppKit scrolls 10 pt a line). Each wheel event
    /// ends a scroll, so a scroll that ends nearer to the bottom than this is
    /// an accidental touch, not a notch up (issue #175).
    static let restTolerance: CGFloat = 8

    private(set) var followsTail = true

    /// True after a jump to an entry of the Cards list, until the user scrolls or
    /// the content fits in the window: the feed does not start to follow
    /// meanwhile (issue #176).
    private(set) var readsEntry = false

    /// True after the user opens or closes a card, until the next change of
    /// the content or until the view is at the bottom again: the interim line
    /// does not scroll the feed meanwhile. It changes several times a second,
    /// so it would move the card at once (issue #175).
    private(set) var interimHeld = false

    /// A user scroll up stops the follow, also within the tolerance: while
    /// cards stream, each update scrolls a following feed back to the bottom,
    /// so a slow scroll never left the tolerance (issue #109). A move down to
    /// within the tolerance starts it again. Growth alone does not: after a
    /// small scroll up, the view can still be within the tolerance. A feed
    /// whose content fits in the window follows: nothing can scroll, so the
    /// user cannot be away from the tail. This also starts the follow again
    /// when a close empties the window, which keeps this state (issue #175).
    /// A view at the bottom ends the hold of the interim line: no opened card
    /// is in place below it. After a jump to an entry on the last page, a move
    /// down to the bottom starts nothing: it is the jump itself, a resize, or a
    /// correction of the lazy stack's height (issue #176).
    mutating func viewportChanged(from previous: TranscriptViewport, to current: TranscriptViewport) {
        if current.fits {
            followsTail = true
            readsEntry = false
        } else if current.movedAway(from: previous) {
            followsTail = false
        } else if !readsEntry, current.isAtBottom, current.visibleBottom > previous.visibleBottom {
            followsTail = true
        }
        if current.isAtBottom { interimHeld = false }
    }

    /// A user scroll starts, before its first report. It ends the hold of a jump.
    mutating func scrollBegan() {
        readsEntry = false
    }

    /// A user scroll ends at `viewport`: SwiftUI's scroll phase goes idle. A
    /// scroll that ends within a few points of the bottom starts the follow
    /// again: a scroll up of a few points stops it, but the view still looks
    /// as if it is at the bottom (issue #175). A wheel notch up still stops it,
    /// and so does a slow scroll up while cards stream, because the content
    /// grows below the view meanwhile (#109). A jump can stop a scroll that still
    /// moves, and the end of that scroll starts nothing.
    mutating func scrollEnded(at viewport: TranscriptViewport) {
        if viewport.restsAtBottom, !readsEntry { followsTail = true }
    }

    /// The user picks an entry of the Cards list, and the view scrolls to it from
    /// `viewport` (issue #176). The user wants to read the entry, so the follow
    /// stops until the user scrolls to the bottom. The geometry alone does not
    /// show it: the lazy stack can correct its height in the same report, which
    /// reads as a layout change. Content that fits in the window cannot scroll,
    /// so it still follows.
    mutating func jumped(from viewport: TranscriptViewport) {
        followsTail = viewport.fits
        readsEntry = !viewport.fits
    }

    /// The user opens or closes a card.
    mutating func cardToggled() {
        interimHeld = true
    }

    /// The feed's content changes. Returns whether it scrolls to the bottom:
    /// only while it follows the tail, and not while the user types in an
    /// editable field, where a scroll takes the focus away (issue #37). The
    /// change ends the hold of the interim line: an opened card scrolls away,
    /// as it did before.
    mutating func contentChanged(editingText: Bool) -> Bool {
        interimHeld = false
        return scrollsToBottom(editingText: editingText)
    }

    /// Whether the feed scrolls to the bottom now: for a change of the interim
    /// line, and for the second scroll after a change. Only while it follows
    /// the tail, not while the user types, and not while the interim line is
    /// held.
    func scrollsToBottom(editingText: Bool) -> Bool {
        followsTail && !editingText && !interimHeld
    }

    /// The content of the live feed that the speech engine and the sidecar
    /// supply: the lines, the notes, and the text, state and activity of each
    /// card. A change is the trigger to follow the tail. A card that streams in
    /// place changes it, although it adds no item (issue #109). An expand or a
    /// collapse does not change it, so it does not scroll by itself.
    struct Content: Equatable {
        struct CardContent: Equatable {
            let id: String
            let body: String
            let state: String
            let activity: String?
        }

        let lines: Int
        /// Echo dedup can remove a line and add one in the same update, so the
        /// count alone does not change.
        let newestLine: UUID?
        let notes: Int
        let cards: [CardContent]

        init(utterances: [Utterance], notes: [EditorialNote], cards: [Card]) {
            lines = utterances.count
            newestLine = utterances.last?.id
            self.notes = notes.count
            self.cards = cards.map {
                CardContent(id: $0.id, body: $0.body, state: $0.state, activity: $0.activity)
            }
        }
    }
}
