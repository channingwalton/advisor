import Foundation

/// The cards and notes of a session (issues #176, #178), which the Sessions
/// detail and the recording window can scroll to. Built from the displayed
/// items, so each entry has a row on the page.
enum SessionCards {
    struct Entry: Identifiable, Equatable {
        enum Kind: Equatable {
            /// A card, by `Card.kind`.
            case card(String)
            case note
        }

        /// The feed row to scroll to: a `FeedItem.id`.
        let id: String
        let kind: Kind
        let title: String
    }

    /// Whether the list fits in a window as a third column. With the sessions
    /// and the cards at their widest, 1120 pt still shows the detail. At the
    /// window's minimum of 860 pt, the three columns clip.
    static func fitsBeside(windowWidth: CGFloat) -> Bool { windowWidth >= 1120 }

    static let titleLimit = 80

    static func entries(for items: [FeedItem]) -> [Entry] {
        items.compactMap { item in
            switch item {
            case .card(let card):
                Entry(
                    id: item.id, kind: .card(card.kind),
                    title: card.title.isEmpty ? firstLine(ofMarkdown: card.body) : firstLine(card.title))
            case .note(_, let text):
                Entry(id: item.id, kind: .note, title: firstLine(ofMarkdown: text))
            case .heading, .transcript:
                nil
            }
        }
    }

    /// The first line of `markdown` with text, as the page shows it: with no list,
    /// heading or inline markers.
    private static func firstLine(ofMarkdown markdown: String) -> String {
        for raw in markdown.components(separatedBy: .newlines) {
            guard let line = MarkdownText.lines(from: raw).first(where: { !$0.text.isEmpty }) else { continue }
            let options = AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnly, failurePolicy: .returnPartiallyParsedIfPossible)
            let shown = (try? AttributedString(markdown: line.text, options: options)).map { String($0.characters) }
            return firstLine(shown ?? line.text)
        }
        return ""
    }

    /// The first line of `text` that is not blank, cut to `titleLimit`.
    private static func firstLine(_ text: String) -> String {
        let line = text.components(separatedBy: .newlines).lazy
            .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        return line.count > titleLimit
            ? String(line.prefix(titleLimit)).trimmingCharacters(in: .whitespaces) + "…" : line
    }
}
