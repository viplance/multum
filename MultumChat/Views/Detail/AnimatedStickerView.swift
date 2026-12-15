import SwiftUI
import Lottie
import MultumCore

@MainActor
final class TGSAnimationCache {
    static let shared = TGSAnimationCache()
    private let cache = NSCache<NSString, LottieAnimation>()

    private init() {
        cache.countLimit = 64
    }

    func animation(for path: String) -> LottieAnimation? {
        cache.object(forKey: path as NSString)
    }

    func store(_ animation: LottieAnimation, for path: String) {
        cache.setObject(animation, forKey: path as NSString)
    }
}

struct TGSAnimatedStickerPlayer: View {
    let url: URL
    let size: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animation: LottieAnimation?
    @State private var didFailToDecode = false

    var body: some View {
        Group {
            if let animation {
                LottieView(animation: animation)
                    .playing(loopMode: reduceMotion ? .playOnce : .loop)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size, height: size)
            } else if didFailToDecode {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.secondary.opacity(0.12))
                    Image(systemName: "face.smiling")
                        .font(.system(size: max(24, size * 0.28)))
                        .foregroundStyle(.secondary)
                }
                .frame(width: size, height: size)
            } else {
                ProgressView()
                    .frame(width: size, height: size)
            }
        }
        .task(id: url) {
            await loadSticker()
        }
    }

    private func loadSticker() async {
        let path = url.path
        if let cached = TGSAnimationCache.shared.animation(for: path) {
            animation = cached
            didFailToDecode = false
            return
        }

        didFailToDecode = false
        let decoded = await Task.detached(priority: .userInitiated) { () -> LottieAnimation? in
            guard let jsonData = try? TGSStickerDecoder.decompress(at: url) else {
                return nil
            }
            return try? LottieAnimation.from(data: jsonData)
        }.value

        if Task.isCancelled { return }

        if let decoded {
            TGSAnimationCache.shared.store(decoded, for: path)
            animation = decoded
        } else {
            didFailToDecode = true
        }
    }
}

struct AnimatedStickerAttachmentView: View {
    let attachment: MessageAttachment
    let localURL: URL?
    let thumbnailURL: URL?
    let hasRemotePayload: Bool
    let isOutgoing: Bool
    let isDownloading: Bool
    var isSelected: Bool = false
    let onDownload: () -> Void
    let onPreview: (URL) -> Void
    let onSave: (URL) -> Void
    var onToggleSelect: (() -> Void)? = nil
    var onForward: (() -> Void)? = nil
    var reactionContextMenu: (() -> AnyView)? = nil
    var messageContextMenu: (() -> AnyView)? = nil
    var onReact: ((String) -> Void)? = nil
    var onReactionUsed: (() -> Void)? = nil
    var messageActionSpecs: (() -> [ContextMenuItemSpec])? = nil

    var body: some View {
        if let localURL {
            Button {
                onPreview(localURL)
            } label: {
                TGSAnimatedStickerPlayer(url: localURL, size: 160)
            }
            .buttonStyle(.plain)
            .help("View \(attachment.filename)")
            .nativeReactionContextMenu(
                priority: 1,
                onReact: onReact,
                onReactionUsed: onReactionUsed,
                macItems: {
                    AttachmentBubbleCard.attachmentContextMenuSpecs(
                        url: localURL,
                        primaryTitle: "View",
                        isSelected: isSelected,
                        onPreview: onPreview,
                        onSave: onSave,
                        onToggleSelect: onToggleSelect,
                        onForward: onForward,
                        messageActionSpecs: messageActionSpecs
                    )
                },
                fallbackMenu: {
                    AnyView(AttachmentBubbleCard.contextMenuItems(
                        url: localURL,
                        primaryTitle: "View",
                        isSelected: isSelected,
                        onPreview: onPreview,
                        onSave: onSave,
                        onToggleSelect: onToggleSelect,
                        onForward: onForward,
                        reactionContextMenu: reactionContextMenu,
                        messageContextMenu: messageContextMenu
                    ))
                }
            )
        } else {
            Button {
                if hasRemotePayload && !isDownloading {
                    onDownload()
                }
            } label: {
                ZStack {
                    if let thumbnailURL,
                       let thumb = AttachmentBubbleCard.loadPlatformImage(path: thumbnailURL.path) {
                        thumb
                            .resizable()
                            .scaledToFit()
                            .frame(width: 160, height: 160)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(Color.black.opacity(0.28))
                            )
                    } else {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(isOutgoing ? Color.black.opacity(0.14) : Color.secondary.opacity(0.12))
                            .frame(width: 160, height: 160)
                    }

                    VStack(spacing: 6) {
                        if isDownloading {
                            ProgressView()
                                .tint(.white)
                            Text("Downloading...")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.white)
                        } else if hasRemotePayload {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.title)
                                .foregroundStyle(.white)
                            Text("Sticker")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.black.opacity(0.45)))
                        } else {
                            Image(systemName: "face.smiling")
                                .font(.title2)
                                .foregroundStyle(isOutgoing ? .white.opacity(0.85) : .secondary)
                            Text("Sticker unavailable")
                                .font(.caption2)
                                .foregroundStyle(isOutgoing ? .white.opacity(0.85) : .secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 8)
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(!hasRemotePayload || isDownloading)
            .nativeReactionContextMenu(
                priority: 1,
                onReact: onReact,
                onReactionUsed: onReactionUsed,
                macItems: {
                    AttachmentBubbleCard.selectionContextMenuSpecs(
                        isSelected: isSelected,
                        onToggleSelect: onToggleSelect,
                        onForward: onForward,
                        messageActionSpecs: messageActionSpecs
                    )
                },
                fallbackMenu: {
                    AnyView(AttachmentBubbleCard.selectionContextMenuItems(
                        isSelected: isSelected,
                        onToggleSelect: onToggleSelect,
                        onForward: onForward,
                        reactionContextMenu: reactionContextMenu,
                        messageContextMenu: messageContextMenu
                    ))
                }
            )
        }
    }
}
