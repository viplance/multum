import SwiftUI
import MultumCore

struct ChatRowView: View {
    let conversation: Conversation
    let descriptor: ProviderDescriptor?
    let accountLabel: String?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Circle()
                    .fill(Color(hex: descriptor?.brandColorHex ?? "#64748B").opacity(0.16))
                    .frame(width: 40, height: 40)
                    .overlay {
                        if conversation.isGroup {
                            Image(systemName: "person.2.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(Color(hex: descriptor?.brandColorHex ?? "#64748B"))
                        } else {
                            Text(initials(for: conversation.title))
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(Color(hex: descriptor?.brandColorHex ?? "#64748B"))
                        }
                    }

                MessengerBadgeView(descriptor: descriptor, fallbackID: conversation.providerID, size: 17)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(.background, lineWidth: 1.5)
                    )
                    .offset(x: 3, y: 3)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    if conversation.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    Text(conversation.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    Text(ConversationDateFormatter.format(conversation.lastMessageAt))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if let accountLabel {
                    Text(accountLabel)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.secondary.opacity(0.15)))
                        .foregroundStyle(.secondary)
                }

                HStack(alignment: .top, spacing: 4) {
                    Text(conversation.lastMessagePreview)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    if conversation.unreadCount > 0 {
                        Text("\(conversation.unreadCount)")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.accentColor))
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func initials(for title: String) -> String {
        let parts = title.split(separator: " ").prefix(2)
        let letters = parts.compactMap { $0.first.map(String.init) }.joined()
        return letters.isEmpty ? "?" : letters.uppercased()
    }
}
