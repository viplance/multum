import SwiftUI
import MultumCore
#if os(macOS)
import AppKit
#endif

private struct SupportedReactionsKey: EnvironmentKey {
    static let defaultValue: [String] = ReactionUsageStore.defaultReactions
}

extension EnvironmentValues {
    var supportedReactions: [String] {
        get { self[SupportedReactionsKey.self] }
        set { self[SupportedReactionsKey.self] = newValue }
    }
}

enum ContextMenuItemSpec {
    case action(title: String, systemImage: String, isDestructive: Bool = false, action: () -> Void)
    case divider
}

extension View {
    @ViewBuilder
    func nativeReactionContextMenu(
        priority: Int = 0,
        onReact: ((String) -> Void)?,
        onReactionUsed: (() -> Void)?,
        macItems: @escaping () -> [ContextMenuItemSpec],
        @ViewBuilder fallbackMenu: () -> AnyView
    ) -> some View {
        #if os(macOS)
        self.overlay(
            RightClickMenuOverlay(
                priority: priority,
                onReact: onReact,
                onReactionUsed: onReactionUsed,
                macItems: macItems
            )
        )
        #else
        self.contextMenu {
            fallbackMenu()
        }
        #endif
    }
}

#if os(macOS)
private struct RightClickMenuOverlay: NSViewRepresentable {
    @Environment(\.supportedReactions) private var supportedReactions
    let priority: Int
    let onReact: ((String) -> Void)?
    let onReactionUsed: (() -> Void)?
    let macItems: () -> [ContextMenuItemSpec]

    func makeNSView(context: Context) -> MenuCaptureNSView {
        let view = MenuCaptureNSView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: MenuCaptureNSView, context: Context) {
        nsView.priority = priority
        nsView.supportedReactions = supportedReactions
        nsView.onReact = onReact
        nsView.onReactionUsed = onReactionUsed
        nsView.macItemsProvider = macItems
    }
}

@MainActor
private final class MenuCaptureNSView: NSView {
    private static let activeViews = NSHashTable<MenuCaptureNSView>.weakObjects()

    var priority: Int = 0
    var supportedReactions: [String] = ReactionUsageStore.defaultReactions
    var onReact: ((String) -> Void)?
    var onReactionUsed: (() -> Void)?
    var macItemsProvider: (() -> [ContextMenuItemSpec])?
    private var activeMenuController: ReactionMenuController?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        Self.activeViews.add(self)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        Self.activeViews.add(self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            Self.activeViews.add(self)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let event = NSApp.currentEvent else { return nil }
        let isRightClick = event.type == .rightMouseDown
        let isCtrlLeftClick = event.type == .leftMouseDown && event.modifierFlags.contains(.control)
        guard isRightClick || isCtrlLeftClick else { return nil }

        let localPoint = convert(point, from: superview)
        guard bounds.contains(localPoint) else { return nil }

        if let window {
            let windowPoint = convert(localPoint, to: nil)
            for other in Self.activeViews.allObjects {
                guard other !== self,
                      other.window === window,
                      other.priority > self.priority,
                      !other.isHiddenOrHasHiddenAncestor else {
                    continue
                }
                let otherPoint = other.convert(windowPoint, from: nil)
                if other.bounds.contains(otherPoint) {
                    return nil
                }
            }
        }
        return self
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        activeMenuController?.dismissPanel()
        let controller = ReactionMenuController()
        let menu = controller.buildMenu(
            supportedReactions: supportedReactions,
            onReact: onReact,
            onReactionUsed: onReactionUsed,
            specs: macItemsProvider?() ?? []
        )
        activeMenuController = controller
        return menu
    }
}

@MainActor
private final class MenuActionTrampoline: NSObject {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    @objc func invoke(_ sender: Any?) {
        handler()
    }
}

@MainActor
private final class ReactionMenuController: NSObject, NSMenuDelegate {
    private weak var menu: NSMenu?
    private var trampolines: [MenuActionTrampoline] = []
    private let panelController = ReactionExpandedPanelController()

    func buildMenu(
        supportedReactions: [String],
        onReact: ((String) -> Void)?,
        onReactionUsed: (() -> Void)?,
        specs: [ContextMenuItemSpec]
    ) -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        self.menu = menu

        let allowed = supportedReactions.isEmpty ? nil : supportedReactions
        panelController.allowedReactions = allowed

        if let onReact {
            let topEmojis = ReactionUsageStore.shared.topReactions(limit: 6, allowed: allowed)
            let topSet = Set(topEmojis)
            let hasMore = ReactionUsageStore.shared.orderedAllReactions(allowed: allowed).contains { !topSet.contains($0) }
            let paletteItem = NSMenuItem()
            let paletteView = ReactionPaletteMenuItemView(
                topEmojis: topEmojis,
                hasMore: hasMore,
                panelController: panelController,
                onSelectEmoji: { [weak menu] emoji in
                    ReactionUsageStore.shared.recordUsage(of: emoji)
                    onReactionUsed?()
                    onReact(emoji)
                    menu?.cancelTracking()
                }
            )
            paletteItem.view = paletteView
            menu.addItem(paletteItem)
            menu.addItem(NSMenuItem.separator())
        }

        for spec in specs {
            switch spec {
            case .divider:
                if let last = menu.items.last, !last.isSeparatorItem {
                    menu.addItem(NSMenuItem.separator())
                }
            case .action(let title, let systemImage, let isDestructive, let action):
                let trampoline = MenuActionTrampoline(action)
                trampolines.append(trampoline)
                let item = NSMenuItem(
                    title: title,
                    action: #selector(MenuActionTrampoline.invoke(_:)),
                    keyEquivalent: ""
                )
                item.target = trampoline
                if isDestructive {
                    item.attributedTitle = NSAttributedString(
                        string: title,
                        attributes: [.foregroundColor: NSColor.systemRed]
                    )
                    if let img = NSImage(systemSymbolName: systemImage, accessibilityDescription: title)?
                        .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.systemRed])) {
                        item.image = img
                    }
                } else {
                    item.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: title)
                }
                menu.addItem(item)
            }
        }

        while let last = menu.items.last, last.isSeparatorItem {
            menu.removeItem(last)
        }

        return menu
    }

    func dismissPanel() {
        panelController.dismiss()
    }

    func menuDidClose(_ menu: NSMenu) {
        panelController.handleMenuDidClose()
    }
}

@MainActor
private final class ReactionHoverButton: NSButton {
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingAreaRef: NSTrackingArea?
    private var isHovered = false

    init(frame frameRect: NSRect, cornerRadius: CGFloat = 6) {
        super.init(frame: frameRect)
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        wantsLayer = true
        layer?.cornerRadius = cornerRadius
        layer?.masksToBounds = true
        updateHighlight()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        updateHighlight()
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        updateHighlight()
        onHoverChanged?(false)
    }

    func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        updateHighlight()
    }

    private func updateHighlight() {
        layer?.backgroundColor = isHovered
            ? NSColor.labelColor.withAlphaComponent(0.12).cgColor
            : NSColor.clear.cgColor
    }
}

@MainActor
private final class ReactionPaletteMenuItemView: NSView {
    private var trampolines: [MenuActionTrampoline] = []
    private let panelController: ReactionExpandedPanelController
    private let onSelectEmoji: (String) -> Void
    private weak var chevronButton: ReactionHoverButton?

    private static let horizontalPadding: CGFloat = 10
    private static let verticalPadding: CGFloat = 6
    private static let emojiButtonWidth: CGFloat = 28
    private static let chevronWidth: CGFloat = 24
    private static let buttonHeight: CGFloat = 28
    private static let spacing: CGFloat = 4

    init(
        topEmojis: [String],
        hasMore: Bool,
        panelController: ReactionExpandedPanelController,
        onSelectEmoji: @escaping (String) -> Void
    ) {
        self.panelController = panelController
        self.onSelectEmoji = onSelectEmoji
        let count = CGFloat(topEmojis.count)
        let width = Self.horizontalPadding * 2
            + count * Self.emojiButtonWidth
            + (hasMore ? Self.chevronWidth : 0)
            + max(0, hasMore ? count : count - 1) * Self.spacing
        let height = Self.verticalPadding * 2 + Self.buttonHeight
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: height))
        autoresizingMask = [.width]

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = Self.spacing
        stack.translatesAutoresizingMaskIntoConstraints = false

        for emoji in topEmojis {
            let btn = ReactionHoverButton(
                frame: NSRect(x: 0, y: 0, width: Self.emojiButtonWidth, height: Self.buttonHeight)
            )
            btn.title = emoji
            btn.font = NSFont.systemFont(ofSize: 17)
            btn.setAccessibilityLabel(emoji)
            let trampoline = MenuActionTrampoline { [weak self] in
                self?.panelController.dismiss()
                self?.onSelectEmoji(emoji)
            }
            trampolines.append(trampoline)
            btn.target = trampoline
            btn.action = #selector(MenuActionTrampoline.invoke(_:))
            btn.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                btn.widthAnchor.constraint(equalToConstant: Self.emojiButtonWidth),
                btn.heightAnchor.constraint(equalToConstant: Self.buttonHeight)
            ])
            stack.addArrangedSubview(btn)
        }

        if hasMore {
            let chevron = ReactionHoverButton(
                frame: NSRect(x: 0, y: 0, width: Self.chevronWidth, height: Self.buttonHeight)
            )
            let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            let chevronImg = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "More reactions")?
                .withSymbolConfiguration(config)
            chevron.image = chevronImg
            chevron.imagePosition = .imageOnly
            chevron.contentTintColor = .secondaryLabelColor
            let chevronTap = MenuActionTrampoline { [weak self, weak chevron] in
                guard let self, let chevron else { return }
                self.panelController.toggle(relativeTo: chevron, onSelectEmoji: self.onSelectEmoji)
            }
            trampolines.append(chevronTap)
            chevron.target = chevronTap
            chevron.action = #selector(MenuActionTrampoline.invoke(_:))
            chevron.onHoverChanged = { [weak self, weak chevron] hovering in
                guard let self, let chevron else { return }
                self.panelController.handleChevronHover(
                    hovering,
                    anchor: chevron,
                    onSelectEmoji: self.onSelectEmoji
                )
            }
            chevron.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                chevron.widthAnchor.constraint(equalToConstant: Self.chevronWidth),
                chevron.heightAnchor.constraint(equalToConstant: Self.buttonHeight)
            ])
            self.chevronButton = chevron
            stack.addArrangedSubview(chevron)
        }

        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.horizontalPadding),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Self.horizontalPadding),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: Self.verticalPadding),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.verticalPadding)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
    }

    deinit {
        let controller = panelController
        Task { @MainActor in
            controller.dismiss()
        }
    }
}

@MainActor
private final class ReactionExpandedPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class ReactionPanelVisualEffectView: NSVisualEffectView {
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingAreaRef: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        onHoverChanged?(false)
    }
}

@MainActor
private final class ReactionExpandedPanelController {
    private var panel: ReactionExpandedPanel?
    private var hideTimer: Timer?
    private var isHoveringChevron = false
    private var isHoveringPanel = false
    private weak var anchorButton: NSButton?
    private var trampolines: [MenuActionTrampoline] = []
    private var gridEntries: [(button: ReactionHoverButton, emoji: String)] = []
    private var activeOnSelect: ((String) -> Void)?
    var allowedReactions: [String]?
    private var pollTimer: Timer?
    private var wasLeftButtonDown = false

    private static let columns = 5
    private static let padding: CGFloat = 8
    private static let cellSize: CGFloat = 28
    private static let spacing: CGFloat = 4

    func handleChevronHover(
        _ hovering: Bool,
        anchor: NSButton,
        onSelectEmoji: @escaping (String) -> Void
    ) {
        isHoveringChevron = hovering
        if hovering {
            invalidateHideTimer()
            show(relativeTo: anchor, onSelectEmoji: onSelectEmoji)
        } else {
            scheduleHideIfNeeded()
        }
    }

    func toggle(relativeTo anchor: NSButton, onSelectEmoji: @escaping (String) -> Void) {
        if let panel, panel.isVisible {
            dismiss()
        } else {
            show(relativeTo: anchor, onSelectEmoji: onSelectEmoji)
        }
    }

    func show(relativeTo anchor: NSButton, onSelectEmoji: @escaping (String) -> Void) {
        guard let anchorWindow = anchor.window else { return }
        invalidateHideTimer()
        anchorButton = anchor

        activeOnSelect = onSelectEmoji

        let topSet = Set(ReactionUsageStore.shared.topReactions(limit: 6, allowed: allowedReactions))
        let gridEmojis = ReactionUsageStore.shared.orderedAllReactions(allowed: allowedReactions).filter { !topSet.contains($0) }
        let rows = max(1, Int(ceil(Double(gridEmojis.count) / Double(Self.columns))))
        let width = Self.padding * 2
            + CGFloat(Self.columns) * Self.cellSize
            + CGFloat(Self.columns - 1) * Self.spacing
        let height = Self.padding * 2
            + CGFloat(rows) * Self.cellSize
            + CGFloat(max(0, rows - 1)) * Self.spacing
        let panelSize = NSSize(width: width, height: height)

        let chevronInWindow = anchor.convert(anchor.bounds, to: nil)
        let chevronScreenRect = anchorWindow.convertToScreen(chevronInWindow)

        var origin = NSPoint(
            x: chevronScreenRect.maxX + 4,
            y: chevronScreenRect.maxY - panelSize.height
        )

        if let visibleFrame = (anchorWindow.screen ?? NSScreen.main)?.visibleFrame {
            if origin.x + panelSize.width > visibleFrame.maxX - 4 {
                origin.x = chevronScreenRect.minX - panelSize.width - 4
            }
            origin.x = max(visibleFrame.minX + 4, min(origin.x, visibleFrame.maxX - panelSize.width - 4))
            origin.y = max(visibleFrame.minY + 4, min(origin.y, visibleFrame.maxY - panelSize.height - 4))
        }

        let targetFrame = NSRect(origin: origin, size: panelSize)

        let effectView = ReactionPanelVisualEffectView(frame: NSRect(origin: .zero, size: panelSize))
        effectView.material = .menu
        effectView.state = .active
        effectView.blendingMode = .behindWindow
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 10
        effectView.layer?.masksToBounds = true
        effectView.layer?.borderWidth = 0.5
        effectView.layer?.borderColor = NSColor.separatorColor.cgColor
        effectView.onHoverChanged = { [weak self] hovering in
            guard let self else { return }
            self.isHoveringPanel = hovering
            if hovering {
                self.invalidateHideTimer()
            } else {
                self.scheduleHideIfNeeded()
            }
        }

        trampolines.removeAll()
        gridEntries.removeAll()
        let vStack = NSStackView()
        vStack.orientation = .vertical
        vStack.alignment = .leading
        vStack.spacing = Self.spacing
        vStack.translatesAutoresizingMaskIntoConstraints = false

        var index = 0
        while index < gridEmojis.count {
            let end = min(index + Self.columns, gridEmojis.count)
            let rowEmojis = Array(gridEmojis[index..<end])
            let hStack = NSStackView()
            hStack.orientation = .horizontal
            hStack.alignment = .centerY
            hStack.spacing = Self.spacing

            for emoji in rowEmojis {
                let btn = ReactionHoverButton(
                    frame: NSRect(x: 0, y: 0, width: Self.cellSize, height: Self.cellSize)
                )
                btn.title = emoji
                btn.font = NSFont.systemFont(ofSize: 17)
                btn.setAccessibilityLabel(emoji)
                let trampoline = MenuActionTrampoline { [weak self] in
                    self?.dismiss()
                    onSelectEmoji(emoji)
                }
                trampolines.append(trampoline)
                btn.target = trampoline
                btn.action = #selector(MenuActionTrampoline.invoke(_:))
                btn.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    btn.widthAnchor.constraint(equalToConstant: Self.cellSize),
                    btn.heightAnchor.constraint(equalToConstant: Self.cellSize)
                ])
                gridEntries.append((button: btn, emoji: emoji))
                hStack.addArrangedSubview(btn)
            }

            vStack.addArrangedSubview(hStack)
            index = end
        }

        effectView.addSubview(vStack)
        NSLayoutConstraint.activate([
            vStack.leadingAnchor.constraint(equalTo: effectView.leadingAnchor, constant: Self.padding),
            vStack.topAnchor.constraint(equalTo: effectView.topAnchor, constant: Self.padding)
        ])

        let panel: ReactionExpandedPanel
        if let existing = self.panel {
            panel = existing
        } else {
            let created = ReactionExpandedPanel(
                contentRect: targetFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            created.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)
            created.isOpaque = false
            created.backgroundColor = .clear
            created.hasShadow = true
            created.isFloatingPanel = true
            created.becomesKeyOnlyIfNeeded = true
            created.worksWhenModal = true
            created.hidesOnDeactivate = false
            created.isReleasedWhenClosed = false
            created.collectionBehavior = [.transient, .ignoresCycle]
            self.panel = created
            panel = created
        }

        panel.contentView = effectView
        panel.setFrame(targetFrame, display: true)
        panel.orderFrontRegardless()
        wasLeftButtonDown = (NSEvent.pressedMouseButtons & 1) != 0
        startPollTimer()
        updateGridHover(at: NSEvent.mouseLocation)
    }

    func handleMenuDidClose() {
        if let panel, panel.isVisible {
            let eventType = NSApp.currentEvent?.type
            let isMouseClick = (NSEvent.pressedMouseButtons & 1) != 0
                || eventType == .leftMouseDown
                || eventType == .leftMouseUp
            if isMouseClick {
                selectEmoji(at: NSEvent.mouseLocation)
            }
        }
        dismiss()
    }

    func dismiss() {
        invalidateHideTimer()
        stopPollTimer()
        isHoveringChevron = false
        isHoveringPanel = false
        wasLeftButtonDown = false
        activeOnSelect = nil
        trampolines.removeAll()
        gridEntries.removeAll()
        panel?.orderOut(nil)
        panel?.contentView = nil
    }

    private func startPollTimer() {
        stopPollTimer()
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pollPointerState()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func stopPollTimer() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    private func pollPointerState() {
        guard let panel, panel.isVisible else { return }
        let screenPoint = NSEvent.mouseLocation
        updateGridHover(at: screenPoint)

        let isLeftDown = (NSEvent.pressedMouseButtons & 1) != 0
        if isLeftDown && !wasLeftButtonDown && panel.frame.contains(screenPoint) {
            wasLeftButtonDown = true
            selectEmoji(at: screenPoint)
            return
        }
        wasLeftButtonDown = isLeftDown
    }

    private func selectEmoji(at screenPoint: NSPoint) {
        guard let panel, panel.isVisible, panel.frame.contains(screenPoint) else {
            return
        }
        let windowPoint = panel.convertPoint(fromScreen: screenPoint)
        for entry in gridEntries {
            let localPoint = entry.button.convert(windowPoint, from: nil)
            if entry.button.bounds.contains(localPoint) {
                let handler = activeOnSelect
                dismiss()
                handler?(entry.emoji)
                return
            }
        }
    }

    private func updateGridHover(at screenPoint: NSPoint) {
        guard let panel, panel.isVisible else { return }
        let windowPoint = panel.convertPoint(fromScreen: screenPoint)
        for entry in gridEntries {
            let localPoint = entry.button.convert(windowPoint, from: nil)
            entry.button.setHovered(entry.button.bounds.contains(localPoint))
        }
    }

    private func invalidateHideTimer() {
        hideTimer?.invalidate()
        hideTimer = nil
    }

    private func scheduleHideIfNeeded() {
        invalidateHideTimer()
        let timer = Timer(timeInterval: 0.12, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateHide()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        hideTimer = timer
    }

    private func evaluateHide() {
        guard !isHoveringChevron && !isHoveringPanel else { return }
        let pointer = NSEvent.mouseLocation
        if let panel, panel.isVisible, panel.frame.insetBy(dx: -2, dy: -2).contains(pointer) {
            return
        }
        if let anchorButton, let anchorWindow = anchorButton.window {
            let rect = anchorWindow.convertToScreen(anchorButton.convert(anchorButton.bounds, to: nil))
            if rect.insetBy(dx: -2, dy: -2).contains(pointer) {
                return
            }
        }
        dismiss()
    }
}
#endif
