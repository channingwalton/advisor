import Foundation

/// The outline of a session (issue #176): the points of its feed that the
/// Sessions detail and the recording window can scroll to. Built from the displayed items, so each entry
/// has a row on the page.
enum SessionOutline {
    struct Entry: Identifiable, Equatable {
        enum Kind: Equatable {
            case heading
            /// A card, by `Card.kind`.
            case card(String)
            case note
            /// A point in the transcript, with its paragraph's `HH:mm`.
            case transcript(time: String)
        }

        /// The feed row to scroll to: a `FeedItem.id` or `FeedParagraph.scrollId`.
        let id: String
        let kind: Kind
        let title: String
    }

    /// Whether the outline fits in a window as a third column. With the list and
    /// the outline at their widest, 1120 pt still shows the detail. At the
    /// window's minimum of 860 pt, the three columns clip.
    static func fitsBeside(windowWidth: CGFloat) -> Bool { windowWidth >= 1120 }

    /// The minutes between transcript points in one stretch. Cards can be far
    /// apart, so a long stretch needs points of its own.
    static let transcriptStep = 5
    static let titleLimit = 80

    static func entries(for items: [FeedItem]) -> [Entry] {
        var out: [Entry] = []
        // The last transcript point of this stretch. A card, a note or a heading
        // ends the stretch, so the next timed paragraph gets an entry (issue #178).
        var lastPoint: Int?
        for item in items {
            if case .transcript = item {} else { lastPoint = nil }
            switch item {
            case .heading(_, let title):
                out.append(Entry(id: item.id, kind: .heading, title: title))
            case .card(let card):
                // The card directly under the Summary heading would repeat it.
                if card.kind == "summary", out.last?.kind == .heading, out.last?.title == "Summary" { continue }
                out.append(Entry(
                    id: item.id, kind: .card(card.kind), title: card.title.isEmpty ? firstLine(ofMarkdown: card.body) : firstLine(card.title)))
            case .note(_, let text):
                out.append(Entry(id: item.id, kind: .note, title: firstLine(ofMarkdown: text)))
            case .transcript(let paragraphs):
                for (index, paragraph) in paragraphs.enumerated() {
                    guard let time = paragraph.time, let minute = minuteOfDay(time) else { continue }
                    // Times have no date, so a session that crosses midnight wraps.
                    if let last = lastPoint, (minute - last + 1440) % 1440 < transcriptStep { continue }
                    lastPoint = minute
                    out.append(Entry(
                        // The recording window's lazy stack finds only its own
                        // rows, which hold one paragraph each.
                        id: index == 0 ? item.id : paragraph.scrollId, kind: .transcript(time: time), title: firstLine(paragraph.text)))
                }
            }
        }
        return out
    }

    private static func minuteOfDay(_ time: String) -> Int? {
        let parts = time.split(separator: ":").compactMap { Int($0) }
        return parts.count == 2 ? parts[0] * 60 + parts[1] : nil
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
