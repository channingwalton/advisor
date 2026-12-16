import CoreGraphics
import Foundation
import Testing

@testable import Advisor

// Replays the traces of quint/TranscriptAutoScroll.qnt on the real
// TranscriptAutoScroll. For each state, it gives `viewportChanged(from:to:)`
// the reports that the action made, in order, and compares `followsTail`,
// `interimHeld` and `readsEntry` with the spec. For a change of the feed's
// content or of the interim line, it also compares the result of
// `contentChanged(editingText:)` or `scrollsToBottom(editingText:)`, which the
// view asks after the report of the new height and before the report of the
// scroll. A card toggle calls `cardToggled()` before its report, a user scroll
// calls `scrollBegan()` first, and its end calls `scrollEnded(at:)`. A jump to
// an outline entry calls `jumped(from:)` with the viewport before it, then its
// report. `quint/generate-traces.sh` writes the traces (see quint/README.md).

private let traces = ItfTraces(spec: "TranscriptAutoScroll")

/// The tolerance of the instance TranscriptAutoScrollSmall, in points.
private let tolerance: CGFloat = 24

/// The rest tolerance of the instance TranscriptAutoScrollSmall, in points.
private let restTolerance: CGFloat = 8

private func viewport(_ value: Any) throws -> TranscriptViewport {
    TranscriptViewport(
        visibleBottom: CGFloat(try Itf.int(Itf.field(value, "visibleBottom"))),
        contentHeight: CGFloat(try Itf.int(Itf.field(value, "contentHeight"))),
        containerHeight: CGFloat(try Itf.int(Itf.field(value, "containerHeight"))))
}

private func reports(_ state: ItfState) throws -> [(previous: TranscriptViewport, current: TranscriptViewport)] {
    try Itf.list(state.variable("reports")).map { report in
        (previous: try viewport(Itf.field(report, "prev")), current: try viewport(Itf.field(report, "cur")))
    }
}

@Test func theTranscriptAutoScrollTracesExist() {
    #expect(!traces.files.isEmpty, "\(traces.noTraces)")
}

@Test func theReplayedInstanceHasTheCodeTolerance() {
    #expect(TranscriptAutoScroll.bottomTolerance == tolerance)
    #expect(TranscriptAutoScroll.restTolerance == restTolerance)
}

@Test(arguments: traces.files)
func transcriptAutoScrollFollowsTheQuintTrace(_ file: String) throws {
    let states = try traces.states(of: file)
    var scroll = TranscriptAutoScroll()
    #expect(scroll.followsTail == (try Itf.bool(states[0].variable("followsTail"))), "\(file), state 0")

    for state in states.dropFirst() {
        let clue = Comment(rawValue: "\(file), state \(state.index), after \(state.action)")
        let changes = try reports(state)
        switch state.action {
        case "userScroll", "scrollDownAndGrow":
            // The scroll phase changes before the first report of the scroll.
            scroll.scrollBegan()
            for change in changes {
                scroll.viewportChanged(from: change.previous, to: change.current)
            }
        case "scrollBegin":
            #expect(changes.isEmpty, clue)
            scroll.scrollBegan()
        case "selectionScroll", "layoutChange", "layoutShift", "clamp", "resize":
            for change in changes {
                scroll.viewportChanged(from: change.previous, to: change.current)
            }
        case "toggleCard":
            scroll.cardToggled()
            for change in changes {
                scroll.viewportChanged(from: change.previous, to: change.current)
            }
        case "jump":
            // The view tells the follow before it scrolls to the entry.
            scroll.jumped(from: try viewport(states[state.index - 1].variable("vp")))
            for change in changes {
                scroll.viewportChanged(from: change.previous, to: change.current)
            }
        case "scrollEnd":
            #expect(changes.isEmpty, clue)
            scroll.scrollEnded(at: try viewport(state.variable("vp")))
        case "contentChange", "interimChange":
            // The report of a new height comes first, then the view asks
            // whether to scroll, then the scroll reports.
            let (height, scrolls) = (
                changes.filter { $0.previous.contentHeight != $0.current.contentHeight },
                changes.filter { $0.previous.contentHeight == $0.current.contentHeight })
            for change in height {
                scroll.viewportChanged(from: change.previous, to: change.current)
            }
            let editing = try Itf.bool(state.variable("editing"))
            let scrolled = state.action == "contentChange"
                ? scroll.contentChanged(editingText: editing)
                : scroll.scrollsToBottom(editingText: editing)
            #expect(scrolled == (try Itf.bool(state.variable("scrolled"))), clue)
            for change in scrolls {
                scroll.viewportChanged(from: change.previous, to: change.current)
            }
        case "toggleEditing":
            #expect(changes.isEmpty, clue)
        default:
            Issue.record("\(clue.rawValue): unknown action")
        }
        #expect(scroll.followsTail == (try Itf.bool(state.variable("followsTail"))), clue)
        #expect(scroll.interimHeld == (try Itf.bool(state.variable("held"))), clue)
        #expect(scroll.readsEntry == (try Itf.bool(state.variable("onEntry"))), clue)
    }
    try traces.recordReplay(of: file)
}
