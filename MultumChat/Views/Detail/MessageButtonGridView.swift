import SwiftUI
import MultumCore

struct MessageButtonGridView: View {
    let rows: [[MessageButton]]
    let accentColor: Color
    let onTap: (MessageButton) -> Void

    var body: some View {
        VStack(spacing: 4) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 4) {
                    ForEach(row) { button in
                        Button {
                            onTap(button)
                        } label: {
                            HStack(spacing: 5) {
                                if let iconName = icon(for: button.kind) {
                                    Image(systemName: iconName)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(button.kind == .unsupported ? .secondary : accentColor)
                                }
                                Text(button.text)
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.primary.opacity(0.06))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(Color.primary.opacity(0.10), lineWidth: 0.75)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(button.kind == .unsupported)
                        .opacity(button.kind == .unsupported ? 0.55 : 1.0)
                    }
                }
            }
        }
    }

    private func icon(for kind: MessageButtonKind) -> String? {
        switch kind {
        case .webApp: return "app.connected.to.app.below.fill"
        case .url: return "arrow.up.right"
        case .switchInline: return "arrowshape.turn.up.right"
        case .callback, .reply, .unsupported: return nil
        }
    }
}
