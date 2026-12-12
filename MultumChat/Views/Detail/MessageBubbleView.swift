import SwiftUI
import MultumCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct MessageBubbleView: View {
    let message: Message
    let brandHex: String
    let showSenderName: Bool
    let onReply: () -> Void

    var body: some View {
        HStack(alignment: .bottom) {
            if message.isOutgoing { Spacer(minLength: 48) }

            VStack(alignment: message.isOutgoing ? .trailing : .leading, spacing: 4) {
                if showSenderName {
                    Text(message.senderName)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color(hex: brandHex))
                        .padding(.horizontal, 4)
                }

                VStack(alignment: .leading, spacing: 6) {
                    if let replyID = message.replyToMessageID {
                        HStack(spacing: 4) {
                            Image(systemName: "arrowshape.turn.up.left.fill")
                                .font(.caption2)
                            Text("Reply to #\(replyID.prefix(8))")
                                .font(.caption2)
                        }
                        .foregroundStyle(message.isOutgoing ? .white.opacity(0.85) : .secondary)
                    }

                    if !message.attachments.isEmpty {
                        ForEach(message.attachments) { attachment in
                            AttachmentBubbleCard(
                                attachment: attachment,
                                isOutgoing: message.isOutgoing
                            )
                        }
                    }

                    if !message.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(message.body)
                            .font(.body)
                            .foregroundStyle(message.isOutgoing ? .white : .primary)
                            .textSelection(.enabled)
                    }

                    HStack(spacing: 6) {
                        Text(message.timestamp, style: .time)
                            .font(.caption2)
                            .foregroundStyle(message.isOutgoing ? .white.opacity(0.75) : .secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(message.isOutgoing ? Color(hex: brandHex) : Color.secondary.opacity(0.14))
                )
                .contextMenu {
                    Button("Reply", systemImage: "arrowshape.turn.up.left") {
                        onReply()
                    }
                }
            }

            if !message.isOutgoing { Spacer(minLength: 48) }
        }
    }
}

private struct AttachmentBubbleCard: View {
    let attachment: MessageAttachment
    let isOutgoing: Bool

    var body: some View {
        if attachment.mimeType.hasPrefix("image/"),
           let path = attachment.localPath,
           let previewImage = loadPlatformImage(path: path) {
            Button {
                openLocalAttachment(path: path)
            } label: {
                previewImage
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: 260, maxHeight: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("Open \(attachment.filename)")
        } else {
            Button {
                if let path = attachment.localPath {
                    openLocalAttachment(path: path)
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: iconName)
                        .font(.title3)
                        .foregroundStyle(isOutgoing ? .white : .accentColor)
                        .frame(width: 30, height: 30)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isOutgoing ? Color.white.opacity(0.18) : Color.accentColor.opacity(0.14))
                        )

                    VStack(alignment: .leading, spacing: 2) {
                        Text(attachment.filename)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(isOutgoing ? .white : .primary)
                            .lineLimit(2)
                        Text(subtitleLabel)
                            .font(.caption2)
                            .foregroundStyle(isOutgoing ? .white.opacity(0.8) : .secondary)
                    }
                }
                .padding(8)
                .frame(maxWidth: 260, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(isOutgoing ? Color.black.opacity(0.15) : Color.secondary.opacity(0.1))
                )
            }
            .buttonStyle(.plain)
            .disabled(attachment.localPath == nil)
        }
    }

    private var iconName: String {
        let ext = (attachment.filename as NSString).pathExtension.lowercased()
        if attachment.mimeType.hasPrefix("audio/") { return "waveform" }
        if attachment.mimeType.hasPrefix("video/") { return "film.fill" }
        if attachment.mimeType.hasPrefix("image/") { return "photo.fill" }
        switch ext {
        case "pdf": return "doc.richtext.fill"
        case "xls", "xlsx", "csv", "numbers": return "tablecells.fill"
        case "doc", "docx", "txt", "rtf", "pages": return "doc.text.fill"
        case "zip", "rar", "7z": return "archivebox.fill"
        default: return "paperclip"
        }
    }

    private var subtitleLabel: String {
        let ext = (attachment.filename as NSString).pathExtension.uppercased()
        let sizeText = attachment.byteSize > 0
            ? ByteCountFormatter.string(fromByteCount: attachment.byteSize, countStyle: .file)
            : nil
        if attachment.mimeType.hasPrefix("audio/") { return "Audio Message" }
        if attachment.mimeType.hasPrefix("video/") { return "Video" }
        if let sizeText, !ext.isEmpty { return "\(ext) · \(sizeText)" }
        if !ext.isEmpty { return "\(ext) Document" }
        return sizeText ?? "Attachment"
    }

    private func loadPlatformImage(path: String) -> Image? {
        #if os(macOS)
        guard let nsImage = NSImage(contentsOfFile: path) else { return nil }
        return Image(nsImage: nsImage)
        #else
        guard let uiImage = UIImage(contentsOfFile: path) else { return nil }
        return Image(uiImage: uiImage)
        #endif
    }

    private func openLocalAttachment(path: String) {
        #if os(macOS)
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
        #endif
    }
}
