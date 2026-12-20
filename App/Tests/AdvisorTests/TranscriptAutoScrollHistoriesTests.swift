import CoreGraphics
import Testing

@testable import Advisor

// Every history of the scroll view's reports, on the real TranscriptAutoScroll.
//
// The view is the only caller of the policy, and it supplies each event on
// the main actor. So this test is the scroll view: it keeps the geometry, and
// calls the policy as TranscriptView does. It also keeps what the code cannot
// see, the cause of each change, and from it the user's intent. After each
// event it compares the policy with that intent.
//
// The test visits each state that the events can reach from a new feed, in
// order of distance, so a failure reports a shortest history. The heights and
// the scroll step are small, and the tolerances are the code's.
// TranscriptAutoScrollTests.swift keeps the named examples.
//
// Assumptions about SwiftUI, from probes in the dev build (#175, #176):
// - It reports each change of the geometry alone, except that a jump, a
//   layout change and a scroll down can come with a new height in the same
//   report. A scroll up with a new height in one report is left out.
// - The report of a new height comes before `onChange` decides. The other
//   order gives the same decisions, except that a held view whose new height
//   is within the tolerance scrolls at the next change, not at this one.
// - The scroll phase is not idle during a user scroll (a wheel event, a drag
//   of the scrollbar, the page keys). It changes before the first report, and
//   goes idle after the last one. `proxy.scrollTo` has no phase, and neither
//   has a text selection that scrolls the feed.
// - A card toggle changes the height, so it gives a report.
//
// Left out: fractional points, the animation of a scroll, and the second
// scroll after a change of the content, on the next turn of the main queue.
// Here the first scroll always ends at the bottom.
//
// This test took the place of quint/TranscriptAutoScroll.qnt and its trace
// replay (quint/README.md, "Retired specs").

/// `bottomTolerance` and `restTolerance`, in points.
private let tolerance = 24
private let restTolerance = 8

/// The heights of the window and of the content that a change picks from, and
/// the step of a user scroll, in points.
private let containers = [200, 300]
private let heights = [160, 240, 256, 320, 400]
private let scrollStep = 8

/// The scroll view's geometry, in whole points.
private struct Geometry: Hashable {
    var bottom: Int
    var content: Int
    var container: Int

    /// The visible bottom at the end of the content.
    var end: Int { max(content, container) }
    var fits: Bool { content <= container }
    var atBottom: Bool { bottom >= content - tolerance }
    var rests: Bool { bottom >= content - restTolerance }

    var viewport: TranscriptViewport {
        TranscriptViewport(
            visibleBottom: CGFloat(bottom), contentHeight: CGFloat(content), containerHeight: CGFloat(container))
    }

    /// The positions that a scroll can reach.
    var positions: [Int] {
        var all = Array(stride(from: container, through: end, by: scrollStep))
        if all.last != end { all.append(end) }
        return all
    }

    /// A move down to the bottom.
    func reaches(from previous: Geometry) -> Bool { atBottom && bottom > previous.bottom }

    func with(bottom: Int? = nil, content: Int? = nil) -> Geometry {
        Geometry(bottom: bottom ?? self.bottom, content: content ?? self.content, container: container)
    }
}

private enum Event: CustomStringConvertible {
    case userScroll(to: Int)
    case selectionScroll(to: Int)
    case scrollDownAndGrow(to: Int, height: Int)
    case scrollBegin
    case scrollEnd
    case jump(to: Int, height: Int)
    case contentChange(height: Int)
    case interimChange(height: Int)
    case toggleCard(height: Int)
    case layoutChange(height: Int)
    case layoutShift(to: Int, height: Int)
    case clamp
    case resize(container: Int)
    case toggleEditing

    var description: String {
        switch self {
        case .userScroll(let to): "userScroll(\(to))"
        case .selectionScroll(let to): "selectionScroll(\(to))"
        case .scrollDownAndGrow(let to, let height): "scrollDownAndGrow(\(to), height \(height))"
        case .scrollBegin: "scrollBegin"
        case .scrollEnd: "scrollEnd"
        case .jump(let to, let height): "jump(\(to), height \(height))"
        case .contentChange(let height): "contentChange(height \(height))"
        case .interimChange(let height): "interimChange(height \(height))"
        case .toggleCard(let height): "toggleCard(height \(height))"
        case .layoutChange(let height): "layoutChange(height \(height))"
        case .layoutShift(let to, let height): "layoutShift(\(to), height \(height))"
        case .clamp: "clamp"
        case .resize(let container): "resize(\(container))"
        case .toggleEditing: "toggleEditing"
        }
    }
}

private enum Cause {
    case userUp, userDown, selectionDown, scrollBegin, scrollEnd, jump
    case contentChange, interimChange, toggleCard, layoutChange, clamp, resize, editToggle
}

/// What the last event did, for the rules that depend on it.
private struct Outcome {
    let cause: Cause
    let before: Geometry
    let wasFollowing: Bool
    /// The viewport of each report, in order.
    var reports: [Geometry] = []
    /// Whether a change of the content or of the interim line scrolled.
    var scrolled = false
}

/// The parts of a state that decide what comes after it.
private struct Key: Hashable {
    let follows, readsEntry, held: Bool
    let geometry: Geometry
    let editing, wantsTail, readsCard, onEntry: Bool
}

private struct Feed {
    /// The real policy.
    var scroll = TranscriptAutoScroll()
    var geometry: Geometry
    /// A text field has the focus.
    var editing = false
    /// The user's intent: follow the tail.
    var wantsTail = true
    /// The user reads a card that they opened or closed, and no content came since.
    var readsCard = false
    /// The user picked an entry of the Cards list, and did not scroll after it.
    var onEntry = false

    var key: Key {
        Key(
            follows: scroll.followsTail, readsEntry: scroll.readsEntry, held: scroll.interimHeld,
            geometry: geometry, editing: editing, wantsTail: wantsTail, readsCard: readsCard, onEntry: onEntry)
    }

    /// The events that can come in this state.
    var events: [Event] {
        var events: [Event] = [.scrollBegin, .scrollEnd, .toggleEditing]
        let inside = geometry.bottom <= geometry.end
        for target in geometry.positions where inside && target != geometry.bottom {
            events += [.userScroll(to: target), .selectionScroll(to: target)]
        }
        for height in heights {
            events += [.contentChange(height: height), .interimChange(height: height)]
            let resized = geometry.with(content: height)
            for target in resized.positions {
                let next = resized.with(bottom: target)
                if !geometry.fits || next == geometry { events.append(.jump(to: target, height: height)) }
                guard height != geometry.content else { continue }
                if inside, target > geometry.bottom { events.append(.scrollDownAndGrow(to: target, height: height)) }
                if target != geometry.bottom { events.append(.layoutShift(to: target, height: height)) }
            }
            if height != geometry.content {
                events += [.toggleCard(height: height), .layoutChange(height: height)]
            }
        }
        if !inside { events.append(.clamp) }
        for container in containers where inside && container != geometry.container {
            events.append(.resize(container: container))
        }
        return events
    }

    /// The scroll view reports `next`.
    private mutating func report(_ next: Geometry, in outcome: inout Outcome) {
        let previous = outcome.reports.last ?? outcome.before
        scroll.viewportChanged(from: previous.viewport, to: next.viewport)
        outcome.reports.append(next)
    }

    /// The intent after the geometry changes to `next`. A feed whose content
    /// fits in the window has no position to keep, so the user wants its tail.
    /// A view that moves down to the bottom is what the user wants, whatever
    /// moves it, except while the user reads an entry (`entry`). A user who
    /// sees the bottom again reads no card in place.
    private mutating func settle(
        _ next: Geometry, _ outcome: Outcome, wants: Bool, readsCard reads: Bool, entry: Bool
    ) {
        wantsTail = wants || next.fits || (!entry && next.reaches(from: geometry))
        readsCard = reads && !next.atBottom
        onEntry = entry && !outcome.reports.contains { $0.fits }
        geometry = next
    }

    /// A change that can scroll: the height becomes `height`, the view asks the
    /// policy, and a scroll to the bottom gives a second report.
    private mutating func grow(
        to height: Int, _ outcome: inout Outcome, readsCard reads: Bool,
        scrolls: (inout TranscriptAutoScroll, Bool) -> Bool
    ) {
        var next = geometry.with(content: height)
        if next != geometry { report(next, in: &outcome) }
        outcome.scrolled = scrolls(&scroll, editing)
        if outcome.scrolled, next.bottom != next.end {
            next.bottom = next.end
            report(next, in: &outcome)
        }
        settle(next, outcome, wants: wantsTail, readsCard: reads, entry: onEntry)
    }

    /// Apply `event` as TranscriptView does.
    mutating func apply(_ event: Event) -> Outcome {
        func outcome(_ cause: Cause) -> Outcome {
            Outcome(cause: cause, before: geometry, wasFollowing: scroll.followsTail)
        }
        switch event {
        case .userScroll(let target):
            // The scroll phase changes before the first report of the scroll.
            let up = target < geometry.bottom
            var result = outcome(up ? .userUp : .userDown)
            scroll.scrollBegan()
            report(geometry.with(bottom: target), in: &result)
            settle(result.reports[0], result, wants: !up && wantsTail, readsCard: readsCard, entry: false)
            return result
        case .selectionScroll(let target):
            // A drag of a text selection past the edge has no scroll phase.
            let up = target < geometry.bottom
            var result = outcome(up ? .userUp : .selectionDown)
            report(geometry.with(bottom: target), in: &result)
            settle(result.reports[0], result, wants: !up && wantsTail, readsCard: readsCard, entry: onEntry)
            return result
        case .scrollDownAndGrow(let target, let height):
            var result = outcome(.userDown)
            scroll.scrollBegan()
            report(geometry.with(bottom: target, content: height), in: &result)
            settle(result.reports[0], result, wants: wantsTail, readsCard: readsCard, entry: false)
            return result
        case .scrollBegin:
            let result = outcome(.scrollBegin)
            scroll.scrollBegan()
            settle(geometry, result, wants: wantsTail, readsCard: readsCard, entry: false)
            return result
        case .scrollEnd:
            let result = outcome(.scrollEnd)
            scroll.scrollEnded(at: geometry.viewport)
            wantsTail = wantsTail || (geometry.rests && !onEntry)
            return result
        case .jump(let target, let height):
            // The view tells the policy before it scrolls to the entry. A jump
            // to an entry that is in place gives no report.
            var result = outcome(.jump)
            let next = geometry.with(bottom: target, content: height)
            scroll.jumped(from: geometry.viewport)
            if next != geometry { report(next, in: &result) }
            wantsTail = next.fits
            readsCard = readsCard && !next.atBottom
            onEntry = !geometry.fits && !result.reports.contains { $0.fits }
            geometry = next
            return result
        case .contentChange(let height):
            var result = outcome(.contentChange)
            grow(to: height, &result, readsCard: false) { scroll, editing in
                scroll.contentChanged(editingText: editing)
            }
            return result
        case .interimChange(let height):
            var result = outcome(.interimChange)
            grow(to: height, &result, readsCard: readsCard) { scroll, editing in
                scroll.scrollsToBottom(editingText: editing)
            }
            return result
        case .toggleCard(let height):
            var result = outcome(.toggleCard)
            scroll.cardToggled()
            report(geometry.with(content: height), in: &result)
            settle(result.reports[0], result, wants: wantsTail, readsCard: true, entry: onEntry)
            return result
        case .layoutChange(let height):
            return move(to: geometry.with(content: height), outcome(.layoutChange))
        case .layoutShift(let target, let height):
            return move(to: geometry.with(bottom: target, content: height), outcome(.layoutChange))
        case .clamp:
            return move(to: geometry.with(bottom: geometry.end), outcome(.clamp))
        case .resize(let container):
            // The top of the visible part stays, inside the content.
            let end = max(geometry.content, container)
            let moved = geometry.bottom - geometry.container + container
            let next = Geometry(
                bottom: min(max(moved, container), end), content: geometry.content, container: container)
            return move(to: next, outcome(.resize))
        case .toggleEditing:
            let result = outcome(.editToggle)
            editing.toggle()
            return result
        }
    }

    /// A change of the geometry that the user did not make.
    private mutating func move(to next: Geometry, _ outcome: Outcome) -> Outcome {
        var result = outcome
        report(next, in: &result)
        settle(next, result, wants: wantsTail, readsCard: readsCard, entry: onEntry)
        return result
    }

    /// The first design rule that this state breaks after `last`, if any.
    func brokenRule(after last: Outcome) -> String? {
        let follows = scroll.followsTail
        let atEnd = geometry.bottom == geometry.end
        let rules: [(String, Bool)] = [
            ("The feed follows its tail exactly when the user wants it to", follows == wantsTail),
            ("The interim line is held exactly while the user reads a card", scroll.interimHeld == readsCard),
            ("The policy knows when the user reads an entry", scroll.readsEntry == onEntry),
            (
                "A following feed is at the bottom after a change of its content, unless the user types",
                !(last.cause == .contentChange && follows && !editing) || atEnd
            ),
            (
                "A following feed is at the bottom after a change of the interim line",
                !(last.cause == .interimChange && follows && !editing && !readsCard) || atEnd
            ),
            ("No change scrolls the feed while the user types", !(editing && last.scrolled)),
            ("A hold means that the view is away from the bottom", !scroll.interimHeld || !geometry.atBottom),
            (
                "A change of the interim line does not move an opened card",
                !(last.cause == .interimChange && readsCard) || !last.scrolled
            ),
            ("A user scroll up stops the follow", last.cause != .userUp || !follows),
            ("After a jump the feed does not follow", !(last.cause == .jump && !geometry.fits) || !follows),
            ("The feed does not follow while the user reads an entry", !scroll.readsEntry || !follows),
            (
                "A scroll that ends within a few points of the bottom follows",
                !(last.cause == .scrollEnd && geometry.rests && !onEntry) || follows
            ),
            (
                "A scroll that ends away from the bottom keeps the follow off",
                !(last.cause == .scrollEnd && !last.wasFollowing && !geometry.rests) || !follows
            ),
            ("A feed whose content fits in the window follows", !geometry.fits || follows),
        ]
        return rules.first { !$0.1 }?.0
    }

    /// The edge states that the exploration must reach, of those that this
    /// state is after `last`.
    func edges(after last: Outcome) -> [String] {
        let follows = scroll.followsTail
        let restarted = !last.wasFollowing && follows
        let newHeight = last.reports.first.map { last.before.content != $0.content } ?? false
        let movedDown = !last.reports.isEmpty && geometry.bottom > last.before.bottom
        let edges: [(String, Bool)] = [
            ("stoppedByScroll", last.cause == .userUp && geometry.atBottom),
            ("restartedByScroll", last.cause == .userDown && follows),
            ("restartedAtRest", last.cause == .scrollEnd && restarted),
            ("restedAway", last.cause == .scrollEnd && !follows),
            ("scrolledToBottom", last.cause == .contentChange && last.scrolled && !last.reports.isEmpty),
            ("interimScrolled", last.cause == .interimChange && last.scrolled && last.reports.count == 2),
            (
                "interimHeldForCard",
                last.cause == .interimChange && readsCard && last.wasFollowing && !geometry.atBottom
            ),
            ("cardToggled", last.cause == .toggleCard && follows),
            ("noScrollWhileEditing", last.cause == .contentChange && editing && !last.scrolled && wantsTail),
            ("clamped", last.cause == .clamp && follows),
            ("shrankWhileFollowing", last.cause == .layoutChange && follows && geometry.bottom > geometry.content),
            ("resizedToBottom", last.cause == .resize && !follows && geometry.atBottom && movedDown),
            ("restartedBySelection", last.cause == .selectionDown && restarted),
            ("endedAfterJump", last.cause == .scrollEnd && onEntry && geometry.rests),
            ("restartedWithNewHeight", last.cause == .userDown && restarted && !geometry.fits && newHeight),
            ("grewWhileScrolledUp", last.cause == .contentChange && !follows && geometry.atBottom),
            ("jumpedAway", last.cause == .jump && last.wasFollowing && !follows && !geometry.atBottom),
            ("jumpedWithNewHeight", last.cause == .jump && !follows && newHeight),
            ("jumpedInPlace", last.cause == .jump && last.wasFollowing && !follows && last.reports.isEmpty),
            ("jumpedToBottom", last.cause == .jump && !follows && geometry.atBottom && movedDown),
            ("jumpedInAFeedThatFits", last.cause == .jump && geometry.fits && last.reports.isEmpty),
            ("shiftedToBottom", last.cause == .layoutChange && !follows && geometry.atBottom && movedDown),
            ("restartedByFit", restarted && geometry.fits),
        ]
        return edges.filter(\.1).map(\.0)
    }
}

private let allEdges: Set<String> = [
    "stoppedByScroll", "restartedByScroll", "restartedAtRest", "restedAway", "scrolledToBottom", "interimScrolled",
    "interimHeldForCard", "cardToggled", "noScrollWhileEditing", "clamped", "shrankWhileFollowing",
    "resizedToBottom", "restartedBySelection", "endedAfterJump", "restartedWithNewHeight", "grewWhileScrolledUp",
    "jumpedAway", "jumpedWithNewHeight", "jumpedInPlace", "jumpedToBottom", "jumpedInAFeedThatFits",
    "shiftedToBottom", "restartedByFit",
]

@Test func theHistoriesUseTheCodeTolerances() {
    #expect(TranscriptAutoScroll.bottomTolerance == CGFloat(tolerance))
    #expect(TranscriptAutoScroll.restTolerance == CGFloat(restTolerance))
}

@Test func theFeedFollowsTheUserThroughEveryHistory() {
    // Each state that was reached, with the state and the event before it.
    var cameFrom = [Key: (Key, Event)?]()
    var queue = [Feed]()
    for container in containers {
        for height in heights {
            let feed = Feed(geometry: Geometry(bottom: max(height, container), content: height, container: container))
            cameFrom[feed.key] = .some(nil)
            queue.append(feed)
        }
    }
    var reached = Set<String>()
    var index = 0
    while index < queue.count {
        let feed = queue[index]
        index += 1
        for event in feed.events {
            var next = feed
            let outcome = next.apply(event)
            if let rule = next.brokenRule(after: outcome) {
                var history = ["\(event)"]
                var key = feed.key
                while let (earlier, step) = cameFrom[key] ?? nil {
                    history.append("\(step)")
                    key = earlier
                }
                let steps = history.reversed().joined(separator: ", ")
                Issue.record("\(rule). From \(key.geometry): \(steps). Now \(next.key)")
                return
            }
            reached.formUnion(next.edges(after: outcome))
            if cameFrom[next.key] == nil {
                cameFrom[next.key] = (feed.key, event)
                queue.append(next)
            }
        }
    }
    // The exploration is not empty: it reaches each edge state.
    #expect(reached == allEdges, "Not reached: \(allEdges.subtracting(reached).sorted())")
    #expect(queue.count > 1_000)
}
