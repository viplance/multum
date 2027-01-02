import SwiftUI

#if os(macOS)
import AppKit

public extension View {
    /// Displays a reliable macOS floating tooltip on mouse hover, including inside List rows and sheets.
    func hoverTooltip(_ text: String) -> some View {
        accessibilityHint(text)
            .overlay {
                MacHoverTooltipView(text: text)
            }
    }
}

private struct MacHoverTooltipView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> TooltipTrackingNSView {
        let view = TooltipTrackingNSView()
        view.tooltipText = text
        return view
    }

    func updateNSView(_ nsView: TooltipTrackingNSView, context: Context) {
        nsView.tooltipText = text
        Task { @MainActor in
            TooltipWindowController.shared.updateIfShowing(text: text, for: nsView)
        }
    }

    static func dismantleNSView(_ nsView: TooltipTrackingNSView, coordinator: ()) {
        nsView.cancelPendingAndHide()
    }
}

private final class TooltipTrackingNSView: NSView {
    var tooltipText: String = ""
    private var trackingArea: NSTrackingArea?

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Transparent to pointer clicks, toggles, buttons, and scrolling.
        nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        let text = tooltipText
        guard !text.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self, self.window != nil else { return }
            TooltipWindowController.shared.scheduleShow(text: text, anchorView: self)
        }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        cancelPendingAndHide()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            cancelPendingAndHide()
        }
    }

    func cancelPendingAndHide() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            TooltipWindowController.shared.hide(for: self)
        }
    }
}

@MainActor
private final class TooltipWindowController {
    static let shared = TooltipWindowController()

    private let panel: NSPanel
    private let effectView: NSVisualEffectView
    private let label: NSTextField
    private weak var currentAnchor: NSView?
    private var pendingWorkItem: DispatchWorkItem?
    private var eventMonitor: Any?

    private init() {
        let panel = NSPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = true
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle]

        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .withinWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 6
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.5
        effect.layer?.borderColor = NSColor.separatorColor.cgColor

        let textField = NSTextField(labelWithString: "")
        textField.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        textField.textColor = NSColor.labelColor
        textField.lineBreakMode = .byTruncatingTail

        effect.addSubview(textField)
        panel.contentView = effect

        self.panel = panel
        self.effectView = effect
        self.label = textField

        // Hide any active or pending tooltip on mouse clicks or scrolling.
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        ) { event in
            Task { @MainActor in
                TooltipWindowController.shared.hideAll()
            }
            return event
        }
    }

    func scheduleShow(text: String, anchorView: NSView) {
        pendingWorkItem?.cancel()
        currentAnchor = anchorView
        let work = DispatchWorkItem { [weak self, weak anchorView] in
            Task { @MainActor in
                guard let self, let anchorView, self.currentAnchor === anchorView else { return }
                self.show(text: text, anchorView: anchorView)
            }
        }
        pendingWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func show(text: String, anchorView: NSView) {
        guard !text.isEmpty, let window = anchorView.window else { return }
        currentAnchor = anchorView
        layoutPanel(text: text, anchorView: anchorView, window: window)
        panel.orderFront(nil)
    }

    func updateIfShowing(text: String, for anchorView: NSView) {
        guard currentAnchor === anchorView, panel.isVisible else { return }
        if text.isEmpty {
            hide(for: anchorView)
            return
        }
        guard let window = anchorView.window else {
            hide(for: anchorView)
            return
        }
        layoutPanel(text: text, anchorView: anchorView, window: window)
    }

    func hide(for anchorView: NSView) {
        guard currentAnchor === anchorView else { return }
        hideAll()
    }

    func hideAll() {
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        currentAnchor = nil
        if panel.isVisible {
            panel.orderOut(nil)
        }
    }

    private func layoutPanel(text: String, anchorView: NSView, window: NSWindow) {
        label.stringValue = text
        label.sizeToFit()

        let hPad: CGFloat = 8
        let vPad: CGFloat = 4
        let size = NSSize(
            width: ceil(label.frame.width) + hPad * 2,
            height: ceil(label.frame.height) + vPad * 2
        )

        effectView.frame = NSRect(origin: .zero, size: size)
        label.frame = NSRect(
            x: hPad,
            y: vPad,
            width: ceil(label.frame.width),
            height: ceil(label.frame.height)
        )

        let anchorRectInWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorScreenRect = window.convertToScreen(anchorRectInWindow)

        let spacing: CGFloat = 5
        var originX = anchorScreenRect.midX - size.width / 2
        var originY = anchorScreenRect.minY - size.height - spacing

        let visibleFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
        if let frame = visibleFrame {
            if originY < frame.minY + 6 {
                originY = anchorScreenRect.maxY + spacing
            }
            originX = max(frame.minX + 6, min(originX, frame.maxX - size.width - 6))
        }

        panel.setFrame(NSRect(origin: NSPoint(x: originX, y: originY), size: size), display: true)
    }
}

#else

public extension View {
    /// Uses standard SwiftUI help text on iOS/iPadOS.
    func hoverTooltip(_ text: String) -> some View {
        help(text)
    }
}

#endif
