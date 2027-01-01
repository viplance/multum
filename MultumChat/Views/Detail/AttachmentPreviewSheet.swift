import AVKit
import SwiftUI
import PDFKit
import WebKit
import MultumCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct AttachmentPreviewItem: Identifiable {
    let id: UUID
    let attachment: MessageAttachment
    let fileURL: URL
    let timestamp: Date?
    let message: Message?

    init(id: UUID, attachment: MessageAttachment, fileURL: URL, timestamp: Date? = nil, message: Message? = nil) {
        self.id = id
        self.attachment = attachment
        self.fileURL = fileURL
        self.timestamp = timestamp
        self.message = message
    }

    static func isVideoAttachment(_ attachment: MessageAttachment, url: URL) -> Bool {
        if attachment.mimeType.hasPrefix("video/") { return true }
        let ext = url.pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "webm", "avi", "mkv"].contains(ext)
    }

    static func isImageAttachment(_ attachment: MessageAttachment, url: URL) -> Bool {
        if attachment.mimeType.hasPrefix("image/") { return true }
        let ext = url.pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "tiff", "bmp"].contains(ext)
    }

    static func isAnimatedSticker(_ attachment: MessageAttachment, url: URL) -> Bool {
        TGSStickerDecoder.isAnimatedSticker(filename: attachment.filename, mimeType: attachment.mimeType)
            || url.pathExtension.lowercased() == "tgs"
    }
}

#if os(macOS)
@MainActor
final class PDFThumbnailRenderer {
    static let shared = PDFThumbnailRenderer()
    private let cache = NSCache<NSString, NSImage>()

    func thumbnail(for url: URL, targetSize: CGSize = CGSize(width: 480, height: 320)) -> Image? {
        let key = url.path as NSString
        if let cached = cache.object(forKey: key) {
            return Image(nsImage: cached)
        }
        guard let doc = PDFDocument(url: url),
              let page = doc.page(at: 0) else {
            return nil
        }
        let thumb = page.thumbnail(of: targetSize, for: .mediaBox)
        cache.setObject(thumb, forKey: key)
        return Image(nsImage: thumb)
    }
}

@MainActor
func saveAttachmentToDisk(attachment: MessageAttachment, sourceURL: URL) {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = attachment.filename
    panel.canCreateDirectories = true
    if let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
        panel.directoryURL = downloads
    }
    if panel.runModal() == .OK, let destination = panel.url {
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: sourceURL, to: destination)
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }
}

@MainActor
final class AttachmentPreviewWindowController {
    static let shared = AttachmentPreviewWindowController()
    private var window: NSWindow?

    func show(item: AttachmentPreviewItem) {
        show(items: [item], initialIndex: 0)
    }

    func show(items: [AttachmentPreviewItem], initialIndex: Int = 0, appState: AppState? = nil) {
        guard !items.isEmpty else { return }
        let clamped = min(max(0, initialIndex), items.count - 1)
        let activeItem = items[clamped]
        let rootView = AttachmentPreviewSheet(
            items: items,
            initialIndex: clamped,
            appState: appState,
            onTitleChange: { [weak self] newTitle in
                self?.window?.title = newTitle
            },
            onClose: { [weak self] in
                self?.close()
            }
        )
        let host = NSHostingController(rootView: rootView)

        if let existing = window {
            let wasVisible = existing.isVisible
            let savedFrame = existing.frame
            existing.title = activeItem.attachment.filename
            existing.contentViewController = host
            if wasVisible {
                existing.setFrame(savedFrame, display: true)
            } else {
                existing.setContentSize(NSSize(width: max(savedFrame.width, 720), height: max(savedFrame.height, 560)))
                existing.center()
            }
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = activeItem.attachment.filename
        win.minSize = NSSize(width: 520, height: 420)
        win.isReleasedWhenClosed = false
        win.contentViewController = host
        win.setContentSize(NSSize(width: 900, height: 720))
        win.center()
        win.makeKeyAndOrderFront(nil)
        self.window = win
    }

    func close() {
        window?.close()
    }
}
#endif

private extension PDFView {
    func configureFitSinglePage() {
        displayMode = .singlePage
        displaysPageBreaks = false
        autoScales = true
        backgroundColor = .clear
    }

    func applyScaleToFitBounds() {
        guard bounds.width > 10, bounds.height > 10, document != nil else { return }
        let fit = scaleFactorForSizeToFit
        if fit > 0, abs(scaleFactor - fit) > 0.001 {
            scaleFactor = fit
        }
    }

    func syncDocument(url: URL, targetPageIndex: Int) {
        if document?.documentURL != url {
            document = PDFDocument(url: url)
        }
        if let doc = document,
           targetPageIndex >= 0,
           targetPageIndex < doc.pageCount,
           let targetPage = doc.page(at: targetPageIndex),
           currentPage != targetPage {
            go(to: targetPage)
        }
        applyScaleToFitBounds()
    }
}

@MainActor
private final class PDFPreviewCoordinator {
    @Binding var currentPageIndex: Int
    @Binding var totalPages: Int
    nonisolated(unsafe) private var observer: NSObjectProtocol?

    init(currentPageIndex: Binding<Int>, totalPages: Binding<Int>) {
        _currentPageIndex = currentPageIndex
        _totalPages = totalPages
    }

    deinit {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func observe(_ view: PDFView) {
        refreshMetadata(from: view)
        observer = NotificationCenter.default.addObserver(
            forName: Notification.Name.PDFViewPageChanged,
            object: view,
            queue: .main
        ) { [weak self, weak view] _ in
            Task { @MainActor in
                guard let self, let view else { return }
                view.applyScaleToFitBounds()
                self.refreshMetadata(from: view)
            }
        }
    }

    func refreshMetadata(from view: PDFView) {
        guard let doc = view.document else { return }
        let count = doc.pageCount
        let idx = view.currentPage.map { doc.index(for: $0) } ?? 0
        Task { @MainActor in
            if self.totalPages != count { self.totalPages = count }
            if self.currentPageIndex != idx { self.currentPageIndex = idx }
        }
    }
}

#if os(macOS)
private final class FitPagePDFView: PDFView {
    override func layout() {
        super.layout()
        applyScaleToFitBounds()
    }
}

private struct PDFKitRepresentedView: NSViewRepresentable {
    let url: URL
    @Binding var currentPageIndex: Int
    @Binding var totalPages: Int

    func makeCoordinator() -> PDFPreviewCoordinator {
        PDFPreviewCoordinator(currentPageIndex: $currentPageIndex, totalPages: $totalPages)
    }

    func makeNSView(context: Context) -> FitPagePDFView {
        let view = FitPagePDFView()
        view.configureFitSinglePage()
        view.syncDocument(url: url, targetPageIndex: currentPageIndex)
        context.coordinator.observe(view)
        return view
    }

    func updateNSView(_ view: FitPagePDFView, context: Context) {
        view.syncDocument(url: url, targetPageIndex: currentPageIndex)
        context.coordinator.refreshMetadata(from: view)
    }
}
#else
@MainActor
final class PDFThumbnailRenderer {
    static let shared = PDFThumbnailRenderer()
    private let cache = NSCache<NSString, UIImage>()

    func thumbnail(for url: URL, targetSize: CGSize = CGSize(width: 480, height: 320)) -> Image? {
        let key = url.path as NSString
        if let cached = cache.object(forKey: key) {
            return Image(uiImage: cached)
        }
        guard let doc = PDFDocument(url: url),
              let page = doc.page(at: 0) else {
            return nil
        }
        let thumb = page.thumbnail(of: targetSize, for: .mediaBox)
        cache.setObject(thumb, forKey: key)
        return Image(uiImage: thumb)
    }
}

private final class FitPagePDFView: PDFView {
    override func layoutSubviews() {
        super.layoutSubviews()
        applyScaleToFitBounds()
    }
}

private struct PDFKitRepresentedView: UIViewRepresentable {
    let url: URL
    @Binding var currentPageIndex: Int
    @Binding var totalPages: Int

    func makeCoordinator() -> PDFPreviewCoordinator {
        PDFPreviewCoordinator(currentPageIndex: $currentPageIndex, totalPages: $totalPages)
    }

    func makeUIView(context: Context) -> FitPagePDFView {
        let view = FitPagePDFView()
        view.configureFitSinglePage()
        view.syncDocument(url: url, targetPageIndex: currentPageIndex)
        context.coordinator.observe(view)
        return view
    }

    func updateUIView(_ view: FitPagePDFView, context: Context) {
        view.syncDocument(url: url, targetPageIndex: currentPageIndex)
        context.coordinator.refreshMetadata(from: view)
    }
}
#endif

struct AttachmentPreviewSheet: View {
    @State private var originalItems: [AttachmentPreviewItem]
    let appState: AppState?
    @State private var deletedMessageIDs: Set<UUID> = []
    @State private var isDeleting = false
    @State private var confirmMessageDeletion = false
    @State private var actionError: String?
    @State private var selectedItemIDs: Set<UUID> = []
    @State private var pendingForwardPayload: ForwardDragPayload?
    @State private var isReactionPickerPresented = false
    private var items: [AttachmentPreviewItem] {
        originalItems.filter { item in item.message.map { !deletedMessageIDs.contains($0.id) } ?? true }
    }
    var onTitleChange: ((String) -> Void)? = nil
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var currentIndex: Int
    @State private var currentPageIndex = 0
    @State private var totalPages = 0
    @State private var zoomScale: CGFloat = 1.0
    @State private var gestureMagnification: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var lastPanOffset: CGSize = .zero
    @State private var videoPlayer: AVPlayer?
    @AppStorage("multum.autoPlayVideosEnabled") private var autoPlayVideosEnabled = true
    @AppStorage("multum.playVideosWithSound") private var playVideosWithSound = true

    init(item: AttachmentPreviewItem, onClose: (() -> Void)? = nil) {
        self.init(items: [item], initialIndex: 0, onClose: onClose)
    }

    init(
        items: [AttachmentPreviewItem],
        initialIndex: Int = 0,
        appState: AppState? = nil,
        onTitleChange: ((String) -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self._originalItems = State(initialValue: items)
        self.appState = appState
        self.onTitleChange = onTitleChange
        self.onClose = onClose
        let clamped = items.isEmpty ? 0 : min(max(0, initialIndex), items.count - 1)
        self._currentIndex = State(initialValue: clamped)
    }

    private var item: AttachmentPreviewItem {
        items[min(max(0, currentIndex), max(0, items.count - 1))]
    }

    private var effectiveZoom: CGFloat {
        min(6.0, max(1.0, zoomScale * gestureMagnification))
    }

    private var isImage: Bool {
        AttachmentPreviewItem.isImageAttachment(item.attachment, url: item.fileURL)
    }

    private var isVideo: Bool {
        AttachmentPreviewItem.isVideoAttachment(item.attachment, url: item.fileURL)
    }

    private var isWebMVideo: Bool {
        item.attachment.mimeType.lowercased().contains("webm")
            || item.fileURL.pathExtension.lowercased() == "webm"
            || item.attachment.filename.lowercased().hasSuffix(".webm")
    }

    private var isPDF: Bool {
        item.attachment.mimeType.localizedCaseInsensitiveContains("pdf")
            || item.fileURL.pathExtension.lowercased() == "pdf"
    }

    private var isAnimatedSticker: Bool {
        AttachmentPreviewItem.isAnimatedSticker(item.attachment, url: item.fileURL)
    }

    private var hasGallerySiblings: Bool {
        items.count > 1
    }

    private var canGoPrevious: Bool {
        currentIndex > 0
    }

    private var canGoNext: Bool {
        currentIndex < items.count - 1
    }

    private var formattedSize: String {
        if item.attachment.byteSize > 0 {
            return ByteCountFormatter.string(fromByteCount: item.attachment.byteSize, countStyle: .file)
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: item.fileURL.path),
           let size = attrs[.size] as? Int64 {
            return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        }
        return ""
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            ZStack {
                previewBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if hasGallerySiblings {
                    galleryNavigationOverlay
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .simultaneousGesture(
                DragGesture(minimumDistance: 24)
                    .onEnded { value in
                        guard hasGallerySiblings, effectiveZoom <= 1.01 else { return }
                        let dx = value.translation.width
                        let dy = value.translation.height
                        guard abs(dx) > abs(dy) else { return }
                        if dx < -50 {
                            goNext()
                        } else if dx > 50 {
                            goPrevious()
                        }
                    }
            )
            if (isImage || isVideo), let message = currentMessage, let appState {
                Divider()
                mediaActionsBar(message: message, appState: appState)
            }
            if isPDF && totalPages > 1 {
                Divider()
                pdfPageBar
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 420)
        #endif
        .onAppear {
            syncVideoPlayer()
        }
        .confirmationDialog(L("Delete Message"), isPresented: $confirmMessageDeletion, titleVisibility: .visible) {
            Button(L("Delete Message"), role: .destructive) { deleteCurrentMessage() }
            Button(L("Cancel"), role: .cancel) {}
        } message: {
            Text(L("This file belongs to a message with multiple attachments. Deleting the message removes all its attachments."))
        }
        .alert(L("Action failed"), isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button(L("OK"), role: .cancel) { actionError = nil }
        } message: {
            Text(actionError ?? "")
        }
        .sheet(item: $pendingForwardPayload) { payload in
            if let appState {
                ForwardPickerSheet(payload: payload) { recipients in
                    Task {
                        await appState.forward(
                            messageIDs: payload.messageIDs,
                            attachmentRefs: payload.attachments,
                            to: recipients
                        )
                        selectedItemIDs.removeAll()
                    }
                }
                .environment(appState)
            }
        }
        .onDisappear {
            videoPlayer?.pause()
            videoPlayer = nil
        }
        .onChange(of: item.id) { _, _ in
            currentPageIndex = 0
            totalPages = 0
            resetZoom()
            syncVideoPlayer()
            onTitleChange?(item.attachment.filename)
        }
        .onChange(of: playVideosWithSound) { _, enabled in
            videoPlayer?.isMuted = !enabled
            if let videoPlayer, videoPlayer.rate > 0 { VideoPlaybackFocus.claim(videoPlayer) }
        }
        .onChange(of: autoPlayVideosEnabled) { _, enabled in
            if enabled, let videoPlayer { VideoPlaybackFocus.claim(videoPlayer); videoPlayer.play() }
        }
    }

    private var currentMessage: Message? {
        guard let original = item.message else { return nil }
        return appState?.messages.first(where: { $0.id == original.id }) ?? original
    }

    private func standardIconLabel(systemImage: String, tint: Color = .secondary, badgeCount: Int = 0) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(tint)
            if badgeCount > 0 {
                Text("\(badgeCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(tint)
            }
        }
        .padding(.horizontal, badgeCount > 0 ? 8 : 0)
        .frame(minWidth: 32, minHeight: 32)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.secondary.opacity(0.12)))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 0.75)
        )
    }

    private func mediaActionsBar(message: Message, appState: AppState) -> some View {
        let descriptor = appState.registry.descriptor(for: message.providerID)
        let emojis = descriptor?.capabilities.contains(.reactions) == true ? (descriptor?.supportedReactions ?? []) : []
        let grouped = Dictionary(grouping: message.reactions, by: \.emoji)
        let isSelected = selectedItemIDs.contains(item.id)
        return HStack(spacing: 8) {
            Button {
                if isSelected {
                    selectedItemIDs.remove(item.id)
                } else {
                    selectedItemIDs.insert(item.id)
                }
            } label: {
                standardIconLabel(
                    systemImage: isSelected ? "checkmark.circle.fill" : "checkmark.circle",
                    tint: isSelected ? .accentColor : .secondary,
                    badgeCount: selectedItemIDs.count
                )
            }
            .buttonStyle(.plain)
            .hoverTooltip(selectedItemIDs.isEmpty ? L("Select") : "\(L("Selected")) (\(selectedItemIDs.count))")
            .accessibilityLabel(L("Select"))
            .accessibilityIdentifier("previewSelectMedia")

            Button {
                presentForwardPicker()
            } label: {
                standardIconLabel(
                    systemImage: "arrowshape.turn.up.right",
                    tint: .secondary,
                    badgeCount: selectedItemIDs.count
                )
            }
            .buttonStyle(.plain)
            .hoverTooltip(selectedItemIDs.isEmpty ? L("Forward") : "\(L("Forward")) (\(selectedItemIDs.count))")
            .accessibilityLabel(L("Forward"))
            .accessibilityIdentifier("previewForwardMedia")

            Button(role: .destructive) {
                if message.attachments.count > 1 { confirmMessageDeletion = true }
                else { deleteCurrentMessage() }
            } label: {
                standardIconLabel(systemImage: "trash", tint: .red)
            }
            .buttonStyle(.plain)
            .disabled(isDeleting)
            .hoverTooltip(isVideo ? L("Delete Video") : L("Delete Image"))
            .accessibilityLabel(isVideo ? L("Delete Video") : L("Delete Image"))
            .accessibilityIdentifier("previewDeleteMedia")
            DebouncedMultumSpinner(isActive: isDeleting, height: 12)
            Spacer(minLength: 8)
            if !grouped.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(grouped.keys.sorted(), id: \.self) { emoji in
                            let reactions = grouped[emoji] ?? []
                            Button {
                                guard emojis.contains(emoji) else { return }
                                Task { await appState.toggleReaction(emoji: emoji, on: message) }
                            } label: {
                                Text("\(emoji) \(reactions.count)")
                            }
                            .tint(reactions.contains(where: \.isFromMe) ? .accentColor : .secondary)
                            .help(reactions.map(\.senderName).joined(separator: ", "))
                            .accessibilityLabel("\(emoji): \(reactions.count)")
                        }
                    }
                }
                .fixedSize(horizontal: true, vertical: true)
            }
            if !emojis.isEmpty {
                Button {
                    isReactionPickerPresented.toggle()
                } label: {
                    standardIconLabel(systemImage: "face.smiling", tint: .secondary)
                }
                .buttonStyle(.plain)
                .hoverTooltip(L("Reactions"))
                .accessibilityIdentifier("previewMediaReactions")
                .popover(isPresented: $isReactionPickerPresented, arrowEdge: .top) {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(32), spacing: 6), count: 6), spacing: 6) {
                        ForEach(emojis, id: \.self) { emoji in
                            Button {
                                isReactionPickerPresented = false
                                Task { await appState.toggleReaction(emoji: emoji, on: message) }
                            } label: {
                                Text(emoji)
                                    .font(.system(size: 20))
                                    .frame(width: 32, height: 32)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(10)
                }
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(12)
        .background(.bar)
    }

    private func presentForwardPicker() {
        let targets = selectedItemIDs.isEmpty
            ? [item]
            : items.filter { selectedItemIDs.contains($0.id) }
        guard !targets.isEmpty else { return }
        let messageIDs = Array(Set(targets.compactMap { $0.message?.id }))
        let attachmentRefs = targets.compactMap { target -> ForwardAttachmentRef? in
            guard let msg = target.message else { return nil }
            return ForwardAttachmentRef(messageID: msg.id, attachmentID: target.attachment.id)
        }
        pendingForwardPayload = ForwardDragPayload(messageIDs: messageIDs, attachments: attachmentRefs)
    }

    private func deleteCurrentMessage() {
        guard !isDeleting, let message = currentMessage, let appState else { return }
        isDeleting = true
        Task { @MainActor in
            let deleted = await appState.deleteMessage(message)
            isDeleting = false
            guard deleted else {
                actionError = appState.lastSyncBanner ?? L("Action failed")
                return
            }
            let selectedID = item.id
            let remaining = items.filter { $0.message?.id != message.id }
            let nextIndex = remaining.firstIndex(where: { $0.id == selectedID }) ?? min(currentIndex, max(0, remaining.count - 1))
            if remaining.isEmpty {
                closePreview()
            } else {
                videoPlayer?.pause()
                deletedMessageIDs.insert(message.id)
                currentIndex = nextIndex
            }
        }
    }

    private func goPrevious() {
        guard canGoPrevious else { return }
        withAnimation(.easeInOut(duration: 0.16)) {
            currentIndex -= 1
        }
    }

    private func goNext() {
        guard canGoNext else { return }
        withAnimation(.easeInOut(duration: 0.16)) {
            currentIndex += 1
        }
    }

    private func syncVideoPlayer() {
        videoPlayer?.pause()
        if isVideo && !isWebMVideo {
            VideoPlaybackFocus.pauseActive()
            let player = AVPlayer(url: item.fileURL)
            player.isMuted = !playVideosWithSound
            videoPlayer = player
            if autoPlayVideosEnabled { VideoPlaybackFocus.claim(player); player.play() }
        } else {
            if isWebMVideo { VideoPlaybackFocus.pauseActive() }
            videoPlayer = nil
        }
    }

    private func closePreview() {
        videoPlayer?.pause()
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    private func zoomIn() {
        zoomScale = min(6.0, zoomScale * 1.25)
    }

    private func zoomOut() {
        let next = max(1.0, zoomScale / 1.25)
        zoomScale = next
        if next <= 1.01 {
            panOffset = .zero
            lastPanOffset = .zero
        }
    }

    private func resetZoom() {
        zoomScale = 1.0
        gestureMagnification = 1.0
        panOffset = .zero
        lastPanOffset = .zero
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.attachment.filename)
                    .font(.headline)
                    .lineLimit(1)
                HStack(spacing: 6) {
                    if hasGallerySiblings {
                        Text("\(currentIndex + 1) / \(items.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if let timestamp = item.timestamp {
                        Text(MessageTimestampFormatter.format(timestamp, locale: locale))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if !formattedSize.isEmpty {
                        Text(formattedSize)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            if isImage {
                HStack(spacing: 6) {
                    Button {
                        zoomOut()
                    } label: {
                        standardIconLabel(systemImage: "minus.magnifyingglass", tint: effectiveZoom <= 1.01 ? .secondary.opacity(0.45) : .secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(effectiveZoom <= 1.01)
                    .keyboardShortcut(.downArrow, modifiers: [])
                    .hoverTooltip("Zoom out (↓)")

                    Button {
                        resetZoom()
                    } label: {
                        Text("\(Int(round(effectiveZoom * 100)))%")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(effectiveZoom <= 1.01 ? Color.secondary.opacity(0.45) : Color.secondary)
                            .padding(.horizontal, 8)
                            .frame(minWidth: 48, minHeight: 32)
                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.secondary.opacity(0.12)))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 0.75)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(effectiveZoom <= 1.01)
                    .keyboardShortcut("0", modifiers: .command)
                    .hoverTooltip("Reset zoom to fit (⌘0)")

                    Button {
                        zoomIn()
                    } label: {
                        standardIconLabel(systemImage: "plus.magnifyingglass", tint: effectiveZoom >= 5.99 ? .secondary.opacity(0.45) : .secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(effectiveZoom >= 5.99)
                    .keyboardShortcut(.upArrow, modifiers: [])
                    .hoverTooltip("Zoom in (↑)")
                }
            }

            #if os(macOS)
            Button {
                saveAttachmentToDisk(attachment: item.attachment, sourceURL: item.fileURL)
            } label: {
                standardIconLabel(systemImage: "square.and.arrow.down", tint: .secondary)
            }
            .buttonStyle(.plain)
            .hoverTooltip(L("Save As..."))
            .accessibilityLabel(L("Save As..."))

            Button {
                NSWorkspace.shared.open(item.fileURL)
            } label: {
                standardIconLabel(systemImage: "arrow.up.forward.app", tint: .secondary)
            }
            .buttonStyle(.plain)
            .hoverTooltip(L("Open"))
            .accessibilityLabel(L("Open"))

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([item.fileURL])
            } label: {
                standardIconLabel(systemImage: "folder", tint: .secondary)
            }
            .buttonStyle(.plain)
            .hoverTooltip(L("Finder"))
            .accessibilityLabel(L("Finder"))
            #else
            ShareLink(item: item.fileURL) {
                Label("Save / Share", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.borderedProminent)
            #endif
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private var galleryNavigationOverlay: some View {
        HStack {
            Button {
                goPrevious()
            } label: {
                Image(systemName: "chevron.left.circle.fill")
                    .font(.system(size: 30))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.45))
            }
            .buttonStyle(.plain)
            .disabled(!canGoPrevious)
            .opacity(canGoPrevious ? 0.9 : 0.25)
            .keyboardShortcut(.leftArrow, modifiers: [])
            .hoverTooltip("Previous media (←)")

            Spacer()

            Button {
                goNext()
            } label: {
                Image(systemName: "chevron.right.circle.fill")
                    .font(.system(size: 30))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.45))
            }
            .buttonStyle(.plain)
            .disabled(!canGoNext)
            .opacity(canGoNext ? 0.9 : 0.25)
            .keyboardShortcut(.rightArrow, modifiers: [])
            .hoverTooltip("Next media (→)")
        }
        .padding(.horizontal, 14)
    }

    private var pdfPageBar: some View {
        HStack(spacing: 14) {
            Button {
                currentPageIndex = max(0, currentPageIndex - 1)
            } label: {
                Label("Previous", systemImage: "chevron.left")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(currentPageIndex <= 0)

            Text("Page \(currentPageIndex + 1) of \(totalPages)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

            Button {
                currentPageIndex = min(totalPages - 1, currentPageIndex + 1)
            } label: {
                Label("Next", systemImage: "chevron.right")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(currentPageIndex >= totalPages - 1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    @ViewBuilder
    private var previewBody: some View {
        if isWebMVideo {
            ZStack {
                Color.black
                WebMVideoPlayerView(
                    fileURL: item.fileURL,
                    autoPlay: autoPlayVideosEnabled,
                    muted: !playVideosWithSound
                )
                .id(item.id)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isVideo {
            ZStack {
                Color.black
                if let videoPlayer {
                    VideoPlayer(player: videoPlayer)
                        .id(item.id)
                        .onAppear { if autoPlayVideosEnabled { videoPlayer.play() } }
                } else {
                    MultumSpinnerView(height: 28, showsTrack: true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isImage, let img = loadPlatformImage(url: item.fileURL) {
            ZStack {
                Color.black.opacity(0.04)
                img
                    .resizable()
                    .scaledToFit()
                    .padding(16)
                    .scaleEffect(effectiveZoom)
                    .offset(panOffset)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                MagnifyGesture()
                    .onChanged { value in
                        gestureMagnification = value.magnification
                    }
                    .onEnded { value in
                        let committed = min(6.0, max(1.0, zoomScale * value.magnification))
                        zoomScale = committed
                        gestureMagnification = 1.0
                        if committed <= 1.01 {
                            panOffset = .zero
                            lastPanOffset = .zero
                        }
                    }
            )
            .simultaneousGesture(
                DragGesture()
                    .onChanged { value in
                        guard effectiveZoom > 1.01 else { return }
                        panOffset = CGSize(
                            width: lastPanOffset.width + value.translation.width,
                            height: lastPanOffset.height + value.translation.height
                        )
                    }
                    .onEnded { _ in
                        guard effectiveZoom > 1.01 else {
                            panOffset = .zero
                            lastPanOffset = .zero
                            return
                        }
                        lastPanOffset = panOffset
                    }
            )
            .onTapGesture(count: 2) {
                withAnimation(.easeInOut(duration: 0.18)) {
                    if effectiveZoom > 1.05 {
                        resetZoom()
                    } else {
                        zoomScale = 2.5
                    }
                }
            }
        } else if isAnimatedSticker {
            ZStack {
                Color.black.opacity(0.04)
                TGSAnimatedStickerPlayer(url: item.fileURL, size: 320)
                    .padding(24)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isPDF {
            PDFKitRepresentedView(
                url: item.fileURL,
                currentPageIndex: $currentPageIndex,
                totalPages: $totalPages
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.opacity(0.04))
        } else {
            VStack(spacing: 16) {
                Image(systemName: "doc.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(Color.accentColor)
                Text(item.attachment.filename)
                    .font(.title3.weight(.semibold))
                if !formattedSize.isEmpty {
                    Text(formattedSize)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                #if os(macOS)
                HStack(spacing: 12) {
                    Button {
                        NSWorkspace.shared.open(item.fileURL)
                    } label: {
                        Label("Open in Default App", systemImage: "arrow.up.forward.app")
                    }
                    .buttonStyle(.borderedProminent)

                    Button {
                        saveAttachmentToDisk(attachment: item.attachment, sourceURL: item.fileURL)
                    } label: {
                        Label("Save As...", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.bordered)
                }
                #else
                ShareLink(item: item.fileURL) {
                    Label("Save or Open in Another App", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.borderedProminent)
                #endif
            }
            .padding(32)
        }
    }

    private func loadPlatformImage(url: URL) -> Image? {
        #if os(macOS)
        guard let nsImage = NSImage(contentsOf: url) else { return nil }
        return Image(nsImage: nsImage)
        #else
        guard let uiImage = UIImage(contentsOfFile: url.path) else { return nil }
        return Image(uiImage: uiImage)
        #endif
    }
}

/// Plays `.webm` (VP8/VP9) videos such as Telegram video stickers via `WKWebView`,
/// since macOS/iOS `AVPlayer` does not natively decode WebM.
struct WebMVideoPlayerView {
    let fileURL: URL
    let autoPlay: Bool
    let muted: Bool

    private func htmlContent() -> String {
        let autoplayAttr = autoPlay ? " autoplay" : ""
        let mutedAttr = muted ? " muted" : ""
        let safeName = fileURL.lastPathComponent
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        return """
        <!DOCTYPE html>
        <html>
        <head>
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        <style>
          html, body { margin: 0; padding: 0; width: 100%; height: 100%; background: #000; display: flex; align-items: center; justify-content: center; overflow: hidden; }
          video { max-width: 100%; max-height: 100%; object-fit: contain; }
        </style>
        </head>
        <body>
          <video src="\(safeName)" controls loop playsinline\(autoplayAttr)\(mutedAttr)></video>
        </body>
        </html>
        """
    }

    private func configure(_ webView: WKWebView) {
        let dir = fileURL.deletingLastPathComponent()
        let htmlURL = dir.appendingPathComponent(".__multum_webm_\(fileURL.lastPathComponent).html")
        try? htmlContent().write(to: htmlURL, atomically: true, encoding: .utf8)
        webView.loadFileURL(htmlURL, allowingReadAccessTo: dir)
    }
}

#if os(macOS)
extension WebMVideoPlayerView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        configure(webView)
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        // Reload only when the view identity changes (handled via `.id(item.id)`).
    }
}
#else
extension WebMVideoPlayerView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = .black
        configure(webView)
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // Reload only when the view identity changes (handled via `.id(item.id)`).
    }
}
#endif
