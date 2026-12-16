import SwiftUI

/// The outline of the Sessions detail and the recording window (issue #176): one
/// row for each entry of `SessionOutline`. A click passes the entry to `onSelect`.
struct SessionOutlineView: View {
    let entries: [SessionOutline.Entry]
    let onSelect: (SessionOutline.Entry) -> Void

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 1) {
                FeedSectionLabel(title: "Outline")
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                if entries.isEmpty {
                    Text("Nothing to list yet.")
                        .font(.system(size: 12)).foregroundStyle(Theme.textTertiary)
                        .padding(.horizontal, 8)
                }
                ForEach(entries) { entry in
                    OutlineRow(entry: entry) { onSelect(entry) }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 12)
        }
    }
}

private struct OutlineRow: View {
    let entry: SessionOutline.Entry
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                marker
                Text(entry.title)
                    .font(.system(size: 12.5, weight: isHeading ? .semibold : .regular))
                    .foregroundStyle(titleColour)
                    .lineLimit(isTranscript ? 1 : 2)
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
        .padding(.top, isHeading ? 8 : 0)
        .onHover { hovering = $0 }
        .help(entry.title)
        .accessibilityLabel(kindName.isEmpty ? entry.title : "\(kindName): \(entry.title)")
    }

    private var isHeading: Bool { entry.kind == .heading }
    private var isTranscript: Bool { if case .transcript = entry.kind { true } else { false } }

    /// The time of a transcript point, or a dot in the colour of the card or
    /// note. One width, so that the titles line up.
    @ViewBuilder private var marker: some View {
        switch entry.kind {
        case .heading:
            EmptyView()
        case .transcript(let time):
            Text(time).font(.system(size: 11)).monospacedDigit()
                .foregroundStyle(Theme.textTertiary)
                .fixedSize()
                .frame(width: Self.markerWidth, alignment: .trailing)
        case .card(let kind):
            dot(FeedCardView.kindColour(kind))
        case .note:
            dot(Theme.noteGreen)
        }
    }

    private func dot(_ colour: Color) -> some View {
        Circle().fill(colour).frame(width: 6, height: 6)
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1.5 }
            .frame(width: Self.markerWidth, alignment: .trailing)
    }

    private static let markerWidth: CGFloat = 32

    private var titleColour: Color {
        switch entry.kind {
        case .heading: Theme.textStrong
        case .card, .note: Theme.textBody
        case .transcript: Theme.textSecondary
        }
    }

    private var kindName: String {
        switch entry.kind {
        case .heading: ""
        case .card(let kind): FeedCardView.kindName(kind)
        case .note: "Note"
        case .transcript(let time): time
        }
    }
}
