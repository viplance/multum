import SwiftUI
import MultumCore

/// Renders one or more messenger badges side-by-side.
/// When multiple conversations are joined, each additional badge overlaps the previous
/// by one third horizontally and alternates vertically in a staggered pattern.
struct JoinedMessengerBadgesView: View {
    struct Entry: Identifiable {
        let id: UUID
        let descriptor: ProviderDescriptor?
        let providerID: ProviderID
        let isDisconnected: Bool
        var presence: UserPresence = .unknown
        var isFilteredOut: Bool = false
    }

    let entries: [Entry]
    let size: CGFloat
    var onSelect: ((Entry) -> Void)? = nil

    private static func dotColor(for presence: UserPresence) -> Color? {
        switch presence {
        case .busy: return Color(.sRGB, red: 1, green: 0, blue: 0, opacity: 1)
        case .online: return .green
        case .away: return .yellow
        case .offline, .unknown: return nil
        }
    }

    var body: some View {
        let overlap = size / 3
        let step = size - overlap
        let stagger: CGFloat = max(2, round(size * 0.14))
        let totalWidth = entries.isEmpty ? size : size + CGFloat(max(0, entries.count - 1)) * step

        ZStack(alignment: .leading) {
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                let yOffset: CGFloat = entries.count > 1
                    ? (index.isMultiple(of: 2) ? -stagger : stagger)
                    : 0
                let isDimmed = entry.isDisconnected || entry.isFilteredOut
                let badge = MessengerBadgeView(
                    descriptor: entry.descriptor,
                    fallbackID: entry.providerID,
                    size: size,
                    isDimmed: isDimmed
                )
                .overlay(
                    RoundedRectangle(cornerRadius: max(4, size * 0.28), style: .continuous)
                        .stroke(
                            (entries.count > 1 && !isDimmed ? Self.dotColor(for: entry.presence) : nil) ?? Color.black.opacity(0.85),
                            lineWidth: (entries.count > 1 && !isDimmed && Self.dotColor(for: entry.presence) != nil) ? 2 : 0.75
                        )
                )
                Group {
                    if let onSelect {
                        Button {
                            onSelect(entry)
                        } label: {
                            badge
                        }
                        .buttonStyle(.plain)
                    } else {
                        badge
                    }
                }
                .offset(x: CGFloat(index) * step, y: yOffset)
                .zIndex(Double(entries.count - index))
            }
        }
        .frame(width: totalWidth, height: size + (entries.count > 1 ? stagger * 2 : 0), alignment: .leading)
    }
}
