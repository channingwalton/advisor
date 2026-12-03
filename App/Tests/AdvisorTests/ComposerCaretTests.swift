import AppKit
import Testing

@testable import Advisor

// Issue #164: the Ask and Note fields put the caret at the end once, on
// focus, through AppKit. A `selection:` binding moved the caret while the
// user typed, when the recording window updated.

@MainActor
private func window(focusing text: String, editable: Bool = true) -> (NSWindow, NSTextView) {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
    let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 20))
    field.string = text
    field.isEditable = editable
    window.contentView?.addSubview(field)
    #expect(window.makeFirstResponder(field))
    // Focusing a field selects all of it.
    field.selectAll(nil)
    return (window, field)
}

@MainActor
@Test func aFocusedDraftGetsTheCaretAtItsEnd() {
    let (window, field) = window(focusing: "Draft kept — café")
    #expect(ComposerCaret.moveToEnd(in: window))
    #expect(field.selectedRange() == NSRange(location: ("Draft kept — café" as NSString).length, length: 0))
}

@MainActor
@Test func noEditableFocusLeavesTheSelection() {
    let (window, field) = window(focusing: "Transcript line", editable: false)
    #expect(!ComposerCaret.moveToEnd(in: window))
    #expect(field.selectedRange() == NSRange(location: 0, length: 15))
    #expect(!ComposerCaret.moveToEnd(in: nil))
}
