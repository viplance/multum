import AVFoundation
import Observation
import SwiftUI
import MultumCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Keep automatically unmuted videos from talking over each other.
@MainActor
enum VideoPlaybackFocus {
    private static weak var activePlayer: AVPlayer?
    static func claim(_ player: AVPlayer) {
        guard !player.isMuted else { return }
        if activePlayer !== player { activePlayer?.pause() }
        activePlayer = player
    }
    static func release(_ player: AVPlayer) {
        if activePlayer === player { activePlayer = nil }
    }
    static func pauseActive() { activePlayer?.pause(); activePlayer = nil }
}

@MainActor @Observable
private final class RoundVideoPlayback {
    private(set) var player: AVPlayer?
    private(set) var isPlaying = false
    private(set) var isMuted = false
    private(set) var position = 0.0
    var duration = 0.0
    private(set) var failed = false
    private var currentURL: URL?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var rateObservation: NSKeyValueObservation?
    private var statusObservation: NSKeyValueObservation?

    func play(url: URL, withSound: Bool) {
        if currentURL != url || failed { stop(reset: true); currentURL = url }
        if player == nil {
            let newPlayer = AVPlayer(url: url)
            player = newPlayer
            if position > 0, duration <= 0 || position < duration - 0.05 {
                newPlayer.seek(to: CMTime(seconds: position, preferredTimescale: 600))
            }
            timeObserver = newPlayer.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.2, preferredTimescale: 600), queue: .main) { [weak self] time in
                Task { @MainActor [weak self] in
                    guard let self, self.player === newPlayer else { return }
                    let seconds = time.seconds
                    if seconds.isFinite { self.position = max(0, seconds) }
                    if let length = newPlayer.currentItem?.duration.seconds, length.isFinite, length > 0 { self.duration = length }
                }
            }
            rateObservation = newPlayer.observe(\.rate, options: [.new]) { [weak self] observed, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.player === observed else { return }
                    self.isPlaying = observed.rate > 0
                }
            }
            if let item = newPlayer.currentItem {
                statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.player?.currentItem === observed else { return }
                        self.failed = observed.status == .failed
                    }
                }
                endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.player === newPlayer else { return }
                        self.isPlaying = false
                        self.position = self.duration
                    }
                }
            }
        }
        guard let player else { return }
        if duration > 0, position >= duration - 0.05 { player.seek(to: .zero); position = 0 }
        setMuted(!withSound)
        VideoPlaybackFocus.claim(player)
        player.play()
        isPlaying = true
    }

    func setMuted(_ value: Bool) {
        isMuted = value
        player?.isMuted = value
        if !value, let player, isPlaying { VideoPlaybackFocus.claim(player) }
    }
    func pause() { player?.pause(); isPlaying = false }
    func stop(reset: Bool = false) {
        pause()
        if let player {
            if let timeObserver { player.removeTimeObserver(timeObserver) }
            VideoPlaybackFocus.release(player)
        }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        rateObservation = nil
        statusObservation = nil
        player = nil
        if reset { position = 0; duration = 0; failed = false }
    }
}

struct RoundVideoAttachmentView: View {
    let attachment: MessageAttachment
    let localURL: URL?
    let thumbnailURL: URL?
    let hasRemotePayload: Bool
    let isDownloading: Bool
    let size: CGFloat
    let onDownload: () -> Void
    let onPreview: (URL) -> Void
    let onSave: (URL) -> Void
    var isSelected = false
    var onToggleSelect: (() -> Void)?
    var onForward: (() -> Void)?
    var onReact: ((String) -> Void)?
    var onReactionUsed: (() -> Void)?
    var reactionContextMenu: (() -> AnyView)?
    var messageContextMenu: (() -> AnyView)?
    var messageActionSpecs: (() -> [ContextMenuItemSpec])?

    @AppStorage("multum.autoPlayVideosEnabled") private var autoPlay = true
    @AppStorage("multum.playVideosWithSound") private var playWithSound = true
    @Environment(\.chatIsScrolling) private var isScrolling
    @Environment(\.scenePhase) private var scenePhase
    @State private var playback = RoundVideoPlayback()
    @State private var poster: Image?
    @State private var visible = false
    @State private var requested = false
    @State private var userPaused = false

    private var playbackURL: URL? {
        visible && !isScrolling && scenePhase == .active && !userPaused && (autoPlay || requested) ? localURL : nil
    }

    var body: some View {
        circleWithMenu
            .overlay(alignment: .bottom) {
                if localURL != nil {
                    HStack(spacing: 12) {
                        Text(timeLabel).font(.caption2.monospacedDigit())
                        Spacer(minLength: 0)
                        Button { playback.setMuted(!playback.isMuted) } label: {
                            Image(systemName: playback.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        }
                        .accessibilityLabel(L(playback.isMuted ? "Unmute" : "Mute"))
                        .accessibilityIdentifier("round-video-mute")
                        Button { openPreview() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                            .accessibilityLabel(L("Open video"))
                    }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(.white)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(.black.opacity(0.5), in: Capsule())
                    .frame(width: size - 64).padding(.bottom, 22)
                }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
            .accessibilityIdentifier("round-video-player")
            .onScrollVisibilityChange(threshold: 0.4) { value in
                visible = value
                if !value { playback.stop() }
            }
            .task(id: playbackURL) {
                guard let url = playbackURL else { playback.pause(); return }
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard !Task.isCancelled else { return }
                playback.play(url: url, withSound: playWithSound || requested)
            }
            .task(id: localURL ?? thumbnailURL) {
                guard let url = localURL ?? thumbnailURL else { return }
                if let image = await ChatMediaPreviewCache.shared.image(for: url, isVideo: localURL != nil), !Task.isCancelled {
                    poster = Image(decorative: image, scale: 1)
                }
                if let localURL, let duration = try? await AVURLAsset(url: localURL).load(.duration),
                   duration.seconds.isFinite, !Task.isCancelled { playback.duration = max(0, duration.seconds) }
            }
            .onChange(of: playWithSound) { _, value in playback.setMuted(!value && !requested) }
            .onChange(of: scenePhase) { _, value in if value != .active { playback.stop() } }
            .onDisappear { visible = false; playback.stop() }
    }

    private var circle: some View {
        Button(action: togglePlayback) {
            ZStack {
                Circle().fill(Color.black)
                if let player = playback.player {
                    RoundVideoSurface(player: player).allowsHitTesting(false)
                } else if let poster {
                    poster.resizable().scaledToFill().frame(width: size, height: size).clipped()
                }
                if isDownloading {
                    MultumSpinnerView(height: 20)
                } else if playback.failed {
                    Text(L("Unable to play video")).font(.caption).foregroundStyle(.white).padding(24)
                } else if localURL == nil || !playback.isPlaying {
                    Image(systemName: localURL == nil ? "arrow.down.circle.fill" : "play.fill")
                        .font(.system(size: 36)).foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.6), radius: 5)
                }
                if playback.duration > 0 {
                    let progress = min(1, playback.position / playback.duration)
                    Circle().trim(from: 0, to: progress)
                        .stroke(.white.opacity(0.85), lineWidth: 3)
                        .rotationEffect(.degrees(-90))
                        .padding(2)
                        .animation(playback.isPlaying ? .linear(duration: 0.2) : nil, value: progress)
                }
            }
            .frame(width: size, height: size).clipShape(Circle()).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L(playback.isPlaying ? "Pause video message" : "Play video message"))
    }

    @ViewBuilder private var circleWithMenu: some View {
        if let localURL {
            circle.nativeReactionContextMenu(priority: 1, onReact: onReact, onReactionUsed: onReactionUsed,
                macItems: {
                    AttachmentBubbleCard.attachmentContextMenuSpecs(url: localURL, primaryTitle: L("Open"), isSelected: isSelected,
                        onPreview: { _ in openPreview() }, onSave: onSave, onToggleSelect: onToggleSelect,
                        onForward: onForward, messageActionSpecs: messageActionSpecs)
                }, fallbackMenu: {
                    AnyView(AttachmentBubbleCard.contextMenuItems(url: localURL, primaryTitle: L("Open"), isSelected: isSelected,
                        onPreview: { _ in openPreview() }, onSave: onSave, onToggleSelect: onToggleSelect,
                        onForward: onForward, reactionContextMenu: reactionContextMenu, messageContextMenu: messageContextMenu))
                })
        } else {
            circle.contextMenu {
                if hasRemotePayload { Button(L("Download Video"), action: onDownload) }
            }
        }
    }

    private func togglePlayback() {
        guard let localURL else {
            guard hasRemotePayload && !isDownloading else { return }
            requested = true; userPaused = false; onDownload(); return
        }
        if playback.isPlaying && playback.isMuted { playback.setMuted(false) }
        else if playback.isPlaying { userPaused = true; playback.pause() }
        else { requested = true; userPaused = false; playback.play(url: localURL, withSound: true) }
    }

    private func openPreview() {
        guard let localURL else { return }
        playback.pause()
        onPreview(localURL)
    }

    private var timeLabel: String {
        let seconds = max(0, Int((playback.isPlaying ? playback.position : playback.duration).rounded(.down)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

#if os(macOS)
private struct RoundVideoSurface: NSViewRepresentable {
    let player: AVPlayer
    final class Surface: NSView {
        override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true; layer = AVPlayerLayer() }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
    func makeNSView(context: Context) -> Surface { let view = Surface(); view.playerLayer.videoGravity = .resizeAspectFill; view.playerLayer.player = player; return view }
    func updateNSView(_ view: Surface, context: Context) { view.playerLayer.player = player }
    static func dismantleNSView(_ view: Surface, coordinator: ()) { view.playerLayer.player = nil }
}
#else
private struct RoundVideoSurface: UIViewRepresentable {
    let player: AVPlayer
    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
    func makeUIView(context: Context) -> Surface { let view = Surface(); view.playerLayer.videoGravity = .resizeAspectFill; view.playerLayer.player = player; return view }
    func updateUIView(_ view: Surface, context: Context) { view.playerLayer.player = player }
    static func dismantleUIView(_ view: Surface, coordinator: ()) { view.playerLayer.player = nil }
}
#endif
