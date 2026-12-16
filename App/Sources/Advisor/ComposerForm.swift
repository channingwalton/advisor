import AppKit
import SwiftUI

/// The Ask and Note popovers' shared body (issue #104): a title, a line saying
/// what happens to the text, a field that grows with it — Return submits, ⌥↵
/// starts a new line — and the submit button. The draft lives with the window,
/// so a click away that closes the popover keeps it.
struct ComposerForm: View {
    let title: String
    let prompt: String
    let placeholder: String
    let submitTitle: String
    let tint: ComposerTint
    @Binding var text: String
    /// The transcript line a right-clicked note goes under, quoted above the
    /// field; nil for the end of the transcript.
    var quote: String? = nil
    /// Drop `quote`, so the note goes at the end of the transcript instead.
    var onClearQuote: (() -> Void)? = nil
    /// The questions in the Ask popover's menu (issue #173); none hides it.
    var standardQuestions: [StandardQuestion] = []
    /// Ask the chosen standard question at once. `text` is not touched, so a
    /// typed draft stays.
    var onStandardQuestion: (String) -> Void = { _ in }
    let onSubmit: () -> Void

    @FocusState private var focused: Bool
    /// The popover's window, where the field's editor is the first responder.
    @State private var host = HostWindow()

    private var canSubmit: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textStrong)
                Spacer()
                if !standardQuestions.isEmpty { questionMenu }
            }
            Text(prompt).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            if let quote {
                HStack(spacing: 4) {
                    Text("Under “\(quote)”")
                        .font(.system(size: 11).italic())
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    if let onClearQuote {
                        CardIconButton(system: "xmark", help: "Add it at the end instead", action: onClearQuote)
                    }
                }
            }
            // No `selection:` binding (issue #164): SwiftUI puts a bound selection
            // back into the field when the view updates, and the recording window
            // updates while the user types. A selection that lagged the typing
            // then moved the caret.
            TextField(placeholder, text: $text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .lineLimit(1...8)
                .focused($focused)
                .onSubmit(submit)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Theme.hairline, lineWidth: 0.5))
            HStack {
                Text("⌥↵ new line").font(.system(size: 11)).foregroundStyle(Theme.textMuted)
                Spacer()
                Button(submitTitle, action: submit)
                    .buttonStyle(ComposerSubmitStyle(tint: tint))
                    .focusEffectDisabled()
                    .disabled(!canSubmit)
            }
        }
        // A fixed column, so a long quoted line truncates rather than widening
        // the popover past its field.
        .frame(width: 340)
        .padding(14)
        .background(HostWindow.Reader(host: host))
        .onAppear { focused = true }
        // Focusing a field selects all of it, and the first key typed would
        // replace a draft kept from a click away. Once focused, put the caret at
        // the end, once: AppKit installs the field editor after this change.
        .onChange(of: focused) { _, isFocused in
            guard isFocused else { return }
            DispatchQueue.main.async { ComposerCaret.moveToEnd(in: host.window) }
        }
    }

    private var questionMenu: some View {
        Menu {
            ForEach(standardQuestions) { question in
                Button(question.menuTitle) { onStandardQuestion(question.text) }
            }
        } label: {
            Text("Standard questions").font(.system(size: 11))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .focusEffectDisabled()
        .help("Ask a standard question at once")
    }

    private func submit() {
        guard canSubmit else { return }
        onSubmit()
    }
}

/// Puts the caret at the end of a composer's field (issue #164).
enum ComposerCaret {
    /// Moves the caret to the end of the text that `window`'s first responder
    /// edits. False, with nothing changed, when no editable text has the focus
    /// there.
    @MainActor @discardableResult
    static func moveToEnd(in window: NSWindow?) -> Bool {
        guard let field = window?.firstResponder as? NSTextView, field.isEditable else { return false }
        field.setSelectedRange(NSRange(location: (field.string as NSString).length, length: 0))
        return true
    }
}

/// The submit button's colours. Note's is green on its tint, as the Note card's
/// label is: white on dark mode's bright green is too faint to read.
struct ComposerTint {
    let fill: Color
    let text: Color

    static let ask = ComposerTint(fill: Theme.accent, text: Theme.onAccent)
    static let note = ComposerTint(fill: Theme.noteGreenTint, text: Theme.noteGreen)
}

/// The Ask / Add note button, dimmed while there's nothing to send.
private struct ComposerSubmitStyle: ButtonStyle {
    let tint: ComposerTint
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(tint.text)
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(tint.fill, in: RoundedRectangle(cornerRadius: 8))
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
    }
}

/// The front window's Ask and Note popovers, for the menu bar's ⌘K and ⇧⌘N
/// (issue #104). A nil action greys its item out.
struct ComposerCommands {
    var ask: (() -> Void)?
    var note: (() -> Void)?
}

extension FocusedValues {
    @Entry var composer: ComposerCommands?
}
