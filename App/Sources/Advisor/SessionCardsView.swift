import SwiftUI

/// The Cards list of the Sessions detail and the recording window (issues #176,
/// #178): one row for each entry of `SessionCards`. A click passes the entry to `onSelect`.
struct SessionCardsView: View {
    let entries: [SessionCards.Entry]
    let onSelect: (SessionCards.Entry) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                FeedSectionLabel(title: "Cards")
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                if entries.isEmpty {
                    Text("No cards yet.")
                        .font(.system(size: 12)).foregroundStyle(Theme.textTertiary)
                        .padding(.horizontal, 8)
                }
                ForEach(entries) { entry in
                    CardRow(entry: entry) { onSelect(entry) }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 12)
        }
    }
}

private struct CardRow: View {
    let entry: SessionCards.Entry
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(colour).frame(width: 6, height: 6)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1.5 }
                Text(entry.title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.textBody)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .background(hovering ? Theme.hoverFill : .clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .help(entry.title)
        .accessibilityLabel(kindName.isEmpty ? entry.title : "\(kindName): \(entry.title)")
    }

    /// The colour of the card or note on the page.
    private var colour: Color {
        switch entry.kind {
        case .card(let kind): FeedCardView.kindColour(kind)
        case .note: Theme.noteGreen
        }
    }

    /// Empty for a blockquote that Advisor did not write.
    private var kindName: String {
        switch entry.kind {
        case .card(let kind): FeedCardView.kindName(kind)
        case .note: "Note"
        }
    }
}
