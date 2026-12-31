#if os(macOS)
import SwiftUI
import AppKit

/// Native multi-line composer: wraps text normally, grows up to `maxLines`, then scrolls.
/// Return sends; Shift/Option+Return inserts a newline.
struct ComposerTextView: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusTick: Int
    var selection: Binding<NSRange>? = nil
    let onSubmit: () -> Void

    static let maxLines = 5
    static let minHeight: CGFloat = 32
    static let horizontalInset: CGFloat = 10

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = PlaceholderTextView()
        textView.delegate = context.coordinator
        textView.placeholder = placeholder
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.textColor = .labelColor
        textView.drawsBackground = false
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityIdentifier("composerTextField")
        textView.string = text

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.documentView = textView
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scroll.documentView as? PlaceholderTextView else { return }
        textView.placeholder = placeholder
        if textView.string != text, !textView.hasMarkedText() {
            textView.string = text
            if let range = selection?.wrappedValue {
                let maxLength = (text as NSString).length
                let loc = min(max(0, range.location), maxLength)
                let len = min(max(0, range.length), maxLength - loc)
                textView.setSelectedRange(NSRange(location: loc, length: len))
            }
            textView.needsDisplay = true
        }
        if context.coordinator.lastFocusTick != focusTick {
            context.coordinator.lastFocusTick = focusTick
            DispatchQueue.main.async { textView.window?.makeFirstResponder(textView) }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView scroll: NSScrollView, context: Context) -> CGSize? {
        guard let textView = scroll.documentView as? NSTextView,
              let container = textView.textContainer,
              let layout = textView.layoutManager else { return nil }
        let width = max(proposal.width ?? 200, 40)
        let font = textView.font ?? .systemFont(ofSize: NSFont.systemFontSize)
        var lineHeight = layout.defaultLineHeight(for: font)
        if layout.numberOfGlyphs > 0 {
            // Real line pitch (includes leading), so N lines fit exactly.
            lineHeight = max(lineHeight, layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil).height)
        }
        // Centre a single line vertically inside the minimum height.
        let vInset = max(6, ((Self.minHeight - lineHeight) / 2).rounded(.down))
        let desiredInset = NSSize(width: Self.horizontalInset, height: vInset)
        let desiredContainerWidth = width - 2 * Self.horizontalInset
        let insetChanged = textView.textContainerInset != desiredInset
        let widthChanged = abs(container.containerSize.width - desiredContainerWidth) > 0.5
        if insetChanged || widthChanged {
            let savedOrigin = scroll.contentView.bounds.origin
            if insetChanged {
                textView.textContainerInset = desiredInset
            }
            if widthChanged {
                container.containerSize = NSSize(width: desiredContainerWidth, height: .greatestFiniteMagnitude)
            }
            layout.ensureLayout(for: container)
            if scroll.contentView.bounds.origin != savedOrigin {
                scroll.contentView.scroll(to: savedOrigin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        } else {
            layout.ensureLayout(for: container)
        }
        let used = max(layout.usedRect(for: container).height, lineHeight)
        let full = used + 2 * vInset
        let cap = lineHeight * CGFloat(Self.maxLines) + 2 * vInset
        let height = max(Self.minHeight, min(full, cap))
        let needsScroller = full > cap
        if scroll.hasVerticalScroller != needsScroller {
            let savedOrigin = scroll.contentView.bounds.origin
            scroll.hasVerticalScroller = needsScroller
            if scroll.contentView.bounds.origin != savedOrigin {
                scroll.contentView.scroll(to: savedOrigin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
        return CGSize(width: width, height: height)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView
        var lastFocusTick: Int

        init(_ parent: ComposerTextView) {
            self.parent = parent
            self.lastFocusTick = parent.focusTick
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            if parent.text != tv.string { parent.text = tv.string }
            parent.selection?.wrappedValue = tv.selectedRange()
            tv.needsDisplay = true
            // Keep the caret visible after the field has resized.
            DispatchQueue.main.async { tv.scrollRangeToVisible(tv.selectedRange()) }
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            let range = tv.selectedRange()
            if let binding = parent.selection, binding.wrappedValue != range {
                binding.wrappedValue = range
            }
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if flags.contains(.shift) || flags.contains(.option) { return false }
            parent.onSubmit()
            return true
        }
    }
}

private final class PlaceholderTextView: NSTextView {
    var placeholder = ""

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText(), !placeholder.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.placeholderTextColor
        ]
        let origin = NSPoint(x: textContainerInset.width, y: textContainerInset.height)
        (placeholder as NSString).draw(at: origin, withAttributes: attrs)
    }
}
#endif
