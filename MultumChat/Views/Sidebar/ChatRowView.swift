import SwiftUI
import MultumCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct ChatRowView: View {
    @Environment(\.locale) private var locale
    let conversation: Conversation
    let descriptor: ProviderDescriptor?
    let accountLabel: String?
    var isDisconnected: Bool = false
    var joinedBadges: [JoinedMessengerBadgesView.Entry] = []
    var combinedPresence: UserPresence? = nil
    var isSwiped: Bool = false
    var isFavorite: Bool = false
    var hasUnreadMention: Bool = false
    var onFavorite: (() -> Void)? = nil
    var onPin: (() -> Void)? = nil
    var onArchive: (() -> Void)? = nil
    var onJoin: (() -> Void)? = nil
    var onSeparate: (() -> Void)? = nil
    var onCloseSwipe: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                ConversationAvatarView(
                    avatarURL: conversation.avatarURL,
                    title: conversation.title,
                    isGroup: conversation.isGroup,
                    brandColorHex: descriptor?.brandColorHex ?? "#64748B",
                    size: 40
                )
                .overlay {
                    if let ringColor = presenceRingColor {
                        Circle()
                            .strokeBorder(ringColor, lineWidth: 2.5)
                    }
                }
                .overlay {
                    if isDisconnected {
                        Circle()
                            .fill(Color.black.opacity(0.45))
                    }
                }
            }
            .frame(width: 40, height: 40)
            .overlay(alignment: .bottomLeading) {
                if joinedBadges.count > 1 {
                    JoinedMessengerBadgesView(entries: joinedBadges, size: 17)
                        .offset(x: 26, y: 6)
                } else {
                    MessengerBadgeView(
                        descriptor: descriptor,
                        fallbackID: conversation.providerID,
                        size: 17,
                        isDimmed: isDisconnected
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(Color.black.opacity(0.85), lineWidth: 0.75)
                    )
                    .offset(x: 26, y: 3)
                }
            }
            .zIndex(1)

            ZStack(alignment: .trailing) {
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
                        Text(ConversationDateFormatter.format(conversation.lastMessageAt, locale: locale))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    if let accountLabel, conversation.providerID != .email {
                        Text(accountLabel)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                            .foregroundStyle(.secondary)
                    }

                    let previewLeadingInset: CGFloat = joinedBadges.count > 1
                        ? CGFloat(joinedBadges.count - 1) * (17 - 17.0 / 3.0) + 2
                        : 0
                    HStack(alignment: .top, spacing: 4) {
                        ChatRowPreviewContent(conversation: conversation)
                            .padding(.leading, previewLeadingInset)
                        Spacer()
                        if conversation.unreadCount > 0 {
                            HStack(spacing: 4) {
                                if hasUnreadMention {
                                    Text("@")
                                        .font(.caption2.bold())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(Color.accentColor))
                                        .accessibilityLabel(L("Unread mention or reply"))
                                }
                                Text("\(conversation.unreadCount)")
                                    .font(.caption2.bold())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.accentColor))
                            }
                        }
                        if conversation.hasSubchats {
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .offset(x: isSwiped ? -16 : 0)
                .opacity(isSwiped ? 0 : 1)
                .allowsHitTesting(!isSwiped)

                HStack(spacing: 6) {
                    if let onFavorite {
                        Button {
                            onCloseSwipe?()
                            onFavorite()
                        } label: {
                            Image(systemName: isFavorite ? "star.slash" : "star.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.yellow))
                        }
                        .buttonStyle(.plain)
                        .help(L(isFavorite ? "Remove from Favorites" : "Add to Favorites"))
                    }
                    if let onPin {
                        Button {
                            onCloseSwipe?()
                            onPin()
                        } label: {
                            Image(systemName: conversation.isPinned ? "pin.slash" : "pin")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.orange))
                        }
                        .buttonStyle(.plain)
                        .help(L(conversation.isPinned ? "Unpin Chat" : "Pin Chat"))
                    }
                    if let onJoin {
                        Button {
                            onCloseSwipe?()
                            onJoin()
                        } label: {
                            Image(systemName: "person.2.badge.plus")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.accentColor))
                        }
                        .buttonStyle(.plain)
                        .help(L("Join"))
                    }
                    if let onSeparate {
                        Button {
                            onCloseSwipe?()
                            onSeparate()
                        } label: {
                            Image(systemName: "link.badge.plus")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.red))
                        }
                        .buttonStyle(.plain)
                        .help(L("Separate Chats"))
                    }
                    if let onArchive {
                        Button {
                            onCloseSwipe?()
                            onArchive()
                        } label: {
                            Image(systemName: conversation.isArchived ? "tray.and.arrow.up" : "archivebox")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 28, height: 28)
                                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.indigo))
                        }
                        .buttonStyle(.plain)
                        .help(L(conversation.isArchived ? "Unarchive" : "Archive"))
                    }
                }
                .offset(x: isSwiped ? 0 : 88)
                .opacity(isSwiped ? 1 : 0)
                .allowsHitTesting(isSwiped)
            }
            .clipped()
        }
        .frame(height: 50, alignment: .center)
        .padding(.vertical, 2)
    }

    private var presenceRingColor: Color? {
        guard !isDisconnected, !conversation.isGroup else { return nil }
        switch combinedPresence ?? conversation.presence {
        case .online:
            return .green
        case .away:
            return .yellow
        case .busy:
            return Color(.sRGB, red: 1, green: 0, blue: 0, opacity: 1)
        case .offline, .unknown:
            return nil
        }
    }
}

// Platform images are immutable after loading and only rendered on the main actor.
private struct LoadedAvatar: @unchecked Sendable {
    #if os(macOS)
    let image: NSImage
    #else
    let image: UIImage
    #endif
}

private enum AvatarImageCache {
    #if os(macOS)
    nonisolated(unsafe) static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 400
        return c
    }()

    static func loadLocalOrData(_ raw: String) -> NSImage? {
        if let hit = cache.object(forKey: raw as NSString) {
            return hit
        }
        let img: NSImage?
        if raw.hasPrefix("data:image/"), let comma = raw.firstIndex(of: ",") {
            let b64 = String(raw[raw.index(after: comma)...])
            img = Data(base64Encoded: b64).flatMap { NSImage(data: $0) }
        } else if raw.hasPrefix("file://"), let url = URL(string: raw) {
            img = NSImage(contentsOf: url)
        } else if raw.hasPrefix("/") {
            img = NSImage(contentsOfFile: raw)
        } else {
            img = nil
        }
        if let img {
            cache.setObject(img, forKey: raw as NSString)
        }
        return img
    }
    #else
    nonisolated(unsafe) static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 400
        return c
    }()

    static func loadLocalOrData(_ raw: String) -> UIImage? {
        if let hit = cache.object(forKey: raw as NSString) {
            return hit
        }
        let img: UIImage?
        if raw.hasPrefix("data:image/"), let comma = raw.firstIndex(of: ",") {
            let b64 = String(raw[raw.index(after: comma)...])
            img = Data(base64Encoded: b64).flatMap { UIImage(data: $0) }
        } else if raw.hasPrefix("file://"), let url = URL(string: raw), let data = try? Data(contentsOf: url) {
            img = UIImage(data: data)
        } else if raw.hasPrefix("/") {
            img = UIImage(contentsOfFile: raw)
        } else {
            img = nil
        }
        if let img {
            cache.setObject(img, forKey: raw as NSString)
        }
        return img
    }
    #endif
}

struct ConversationAvatarView: View {
    let avatarURL: String?
    let title: String
    let isGroup: Bool
    let brandColorHex: String
    let size: CGFloat

    @State private var localAvatar: LoadedAvatar?

    var body: some View {
        Group {
            if let raw = avatarURL, !raw.isEmpty {
                if let platformImage = localAvatar?.image {
                    #if os(macOS)
                    Image(nsImage: platformImage)
                        .resizable()
                        .scaledToFill()
                    #else
                    Image(uiImage: platformImage)
                        .resizable()
                        .scaledToFill()
                    #endif
                } else {
                    fallbackAvatar
                }
            } else {
                fallbackAvatar
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: avatarURL) {
            localAvatar = nil
            guard let raw = avatarURL, !raw.isEmpty else { return }
            if let cached = AvatarImageCache.cache.object(forKey: raw as NSString) {
                localAvatar = LoadedAvatar(image: cached)
                return
            }
            if raw.hasPrefix("http://") || raw.hasPrefix("https://"), let url = URL(string: raw) {
                guard let (data, _) = try? await URLSession.shared.data(from: url),
                      !Task.isCancelled else { return }
                #if os(macOS)
                if let img = NSImage(data: data) {
                    AvatarImageCache.cache.setObject(img, forKey: raw as NSString)
                    localAvatar = LoadedAvatar(image: img)
                }
                #else
                if let img = UIImage(data: data) {
                    AvatarImageCache.cache.setObject(img, forKey: raw as NSString)
                    localAvatar = LoadedAvatar(image: img)
                }
                #endif
                return
            }
            let loaded = await Task.detached(priority: .utility) {
                AvatarImageCache.loadLocalOrData(raw).map { LoadedAvatar(image: $0) }
            }.value
            guard !Task.isCancelled else { return }
            localAvatar = loaded
        }
    }

    private var fallbackAvatar: some View {
        Circle()
            .fill(Color(hex: brandColorHex).opacity(0.16))
            .overlay {
                if isGroup {
                    Image(systemName: "person.2.fill")
                        .font(.system(size: size * 0.375, weight: .semibold))
                        .foregroundStyle(Color(hex: brandColorHex))
                } else {
                    Text(initials(for: title))
                        .font(.system(size: size * 0.35, weight: .bold))
                        .foregroundStyle(Color(hex: brandColorHex))
                }
            }
    }

    private func initials(for title: String) -> String {
        let parts = title.split(separator: " ").prefix(2)
        let letters = parts.compactMap { $0.first.map(String.init) }.joined()
        return letters.isEmpty ? "?" : letters.uppercased()
    }
}
