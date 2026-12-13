import SwiftUI
import MultumCore

/// Renders grouped email messages from a single sender, organized into
/// reply-linked chains (`Message-ID` / `In-Reply-To` / `References`).
struct EmailThreadView: View {
    let messages: [Message]
    let onReplyToMessage: (Message) -> Void

    private var threads: [EmailThread] {
        EmailThreadingEngine.buildThreads(from: messages)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(threads) { thread in
                    VStack(alignment: .leading, spacing: 10) {
                        // Thread Subject Header
                        HStack {
                            Image(systemName: "envelope.open.fill")
                                .foregroundStyle(.blue)
                            Text(thread.subject)
                                .font(.headline)
                            Spacer()
                            Text("\(thread.nodes.count) message\(thread.nodes.count == 1 ? "" : "s")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.bottom, 4)

                        // Linked Reply Chain
                        ForEach(thread.nodes) { node in
                            let indent = CGFloat(min(node.replyDepth, 4)) * 20
                            HStack(alignment: .top, spacing: 8) {
                                if node.replyDepth > 0 {
                                    RoundedRectangle(cornerRadius: 2)
                                        .fill(Color.blue.opacity(0.45))
                                        .frame(width: 3)
                                        .padding(.leading, indent)
                                }

                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text(node.message.isOutgoing ? "You" : node.message.senderName)
                                            .font(.subheadline.weight(.semibold))
                                        if node.replyDepth > 0 {
                                            Label("Reply", systemImage: "arrowshape.turn.up.left.fill")
                                                .font(.caption2)
                                                .foregroundStyle(.blue)
                                        }
                                        Spacer()
                                        Text(node.message.timestamp, style: .date)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        Text(node.message.timestamp, style: .time)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        if node.message.isOutgoing {
                                            DeliveryStatusBadge(
                                                status: node.message.deliveryStatus,
                                                isOnBrandBackground: false
                                            )
                                        }
                                    }

                                    Text(node.message.body)
                                        .font(.body)
                                        .textSelection(.enabled)

                                    HStack {
                                        if let mid = node.message.emailMessageID {
                                            Text(mid)
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.tertiary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        Button {
                                            onReplyToMessage(node.message)
                                        } label: {
                                            Label("Reply to thread", systemImage: "arrowshape.turn.up.left")
                                                .font(.caption)
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                    }
                                }
                                .padding(12)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(node.message.isOutgoing ? Color.blue.opacity(0.10) : Color.secondary.opacity(0.08))
                                )
                            }
                        }
                    }
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                    )
                }
            }
            .padding(16)
        }
        .defaultScrollAnchor(.bottom)
    }
}
