import SwiftUI
import Translation
import WebKit
import MultumCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Renders grouped email messages from a single sender, organized into
/// reply-linked chains (`Message-ID` / `In-Reply-To` / `References`).
struct EmailThreadView: View {
    let messages: [Message]
    let onReplyToMessage: (Message) -> Void
    var onForwardMessage: ((Message) -> Void)? = nil
    var onDeleteMessage: ((Message) -> Void)? = nil
    var onDeleteThread: (([Message]) -> Void)? = nil

    @State private var expandedMessages: Set<UUID> = []
    @State private var expandableMessages: Set<UUID> = []
    @State private var showingOriginalMessages: Set<UUID> = []
    @State private var translationTargetMessage: Message?
    @State private var showSystemTranslation = false

    private func translatableText(for message: Message) -> String {
        let cleaned = ChatRowPreviewContent.stripHTMLPreview(message.body)
        if !cleaned.isEmpty {
            return cleaned
        }
        return message.subject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private func expanded(_ id: UUID) -> Binding<Bool> {
        Binding(get: { expandedMessages.contains(id) }, set: { value in
            if value { expandedMessages.insert(id) } else { expandedMessages.remove(id) }
        })
    }

    private func expandable(_ id: UUID) -> Binding<Bool> {
        Binding(get: { expandableMessages.contains(id) }, set: { value in
            if value { expandableMessages.insert(id) } else { expandableMessages.remove(id) }
        })
    }

    private var threads: [EmailThread] {
        EmailThreadingEngine.buildThreads(from: messages)
    }

    private func displayedSubject(for thread: EmailThread) -> String {
        if let first = thread.nodes.first?.message,
           let lang = first.translatedLanguage,
           !showingOriginalMessages.contains(first.id),
           let translated = UserDefaults.standard.string(forKey: "multum.translation.subject.\(first.id.uuidString).\(lang)"),
           !translated.isEmpty {
            return translated
        }
        return thread.subject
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
                            Text(displayedSubject(for: thread))
                                .font(.headline)
                            Spacer()
                            if thread.nodes.count > 1 {
                                Text("\(thread.nodes.count) messages")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.bottom, 4)
                        .contentShape(Rectangle())
                        .draggable(ForwardDragPayload(messageIDs: thread.nodes.map(\.message.id), attachments: []).encodedString())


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
                                        if expandableMessages.contains(node.message.id) {
                                            EmailExpansionButton(isExpanded: expanded(node.message.id))
                                        }
                                        if node.message.isOutgoing {
                                            DeliveryStatusBadge(
                                                status: node.message.deliveryStatus,
                                                isOnBrandBackground: false
                                            )
                                        }
                                    }

                                    if let translated = node.message.translatedBody,
                                       !translated.isEmpty,
                                       !showingOriginalMessages.contains(node.message.id) {
                                        if EmailHTMLBodyView.looksLikeHTML(translated) {
                                            EmailHTMLBodyView(html: translated, isExpanded: expanded(node.message.id), canExpand: expandable(node.message.id))
                                        } else {
                                            EmailPlainTextBodyView(text: translated, isExpanded: expanded(node.message.id), canExpand: expandable(node.message.id))
                                        }
                                        Button {
                                            showingOriginalMessages.insert(node.message.id)
                                        } label: {
                                            Label(L("Show Original"), systemImage: "text.bubble")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        .buttonStyle(.plain)
                                    } else {
                                        if EmailHTMLBodyView.looksLikeHTML(node.message.body) {
                                            EmailHTMLBodyView(html: node.message.body, isExpanded: expanded(node.message.id), canExpand: expandable(node.message.id))
                                        } else {
                                            EmailPlainTextBodyView(text: node.message.body, isExpanded: expanded(node.message.id), canExpand: expandable(node.message.id))
                                        }
                                        if let translated = node.message.translatedBody, !translated.isEmpty {
                                            Button {
                                                showingOriginalMessages.remove(node.message.id)
                                            } label: {
                                                Label(L("Show Translation"), systemImage: "translate")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }

                                    HStack {
                                        if let mid = node.message.emailMessageID {
                                            Text(mid)
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.tertiary)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                        if let onForwardMessage {
                                            Button {
                                                onForwardMessage(node.message)
                                            } label: {
                                                Label(L("Forward"), systemImage: "arrowshape.turn.up.right")
                                                    .font(.caption)
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.mini)
                                        }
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
                                .contentShape(Rectangle())
                                .draggable(ForwardDragPayload(messageIDs: [node.message.id], attachments: []).encodedString())
                                .nativeReactionContextMenu(
                                    priority: 1,
                                    onReact: nil,
                                    onReactionUsed: nil,
                                    macItems: {
                                        var items: [ContextMenuItemSpec] = [
                                            .action(title: L("Reply"), systemImage: "arrowshape.turn.up.left") {
                                                onReplyToMessage(node.message)
                                            }
                                        ]
                                        if let translated = node.message.translatedBody, !translated.isEmpty {
                                            let isShowingOriginal = showingOriginalMessages.contains(node.message.id)
                                            items.append(.action(
                                                title: isShowingOriginal ? L("Show Translation") : L("Show Original"),
                                                systemImage: isShowingOriginal ? "translate" : "text.bubble"
                                            ) {
                                                if isShowingOriginal {
                                                    showingOriginalMessages.remove(node.message.id)
                                                } else {
                                                    showingOriginalMessages.insert(node.message.id)
                                                }
                                            })
                                        } else {
                                            items.append(.action(title: L("Translate"), systemImage: "translate") {
                                                translationTargetMessage = node.message
                                                showSystemTranslation = true
                                            })
                                        }
                                        if let onForwardMessage {
                                            items.append(.action(title: L("Forward"), systemImage: "arrowshape.turn.up.right") {
                                                onForwardMessage(node.message)
                                            })
                                        }
                                        if let onDeleteMessage {
                                            items += [.divider, .action(title: L("Delete Email"), systemImage: "trash", isDestructive: true) {
                                                onDeleteMessage(node.message)
                                            }]
                                        }
                                        return items
                                    },
                                    fallbackMenu: {
                                        AnyView(Group {
                                            Button { onReplyToMessage(node.message) } label: {
                                                Label(L("Reply"), systemImage: "arrowshape.turn.up.left")
                                            }
                                            if let translated = node.message.translatedBody, !translated.isEmpty {
                                                let isShowingOriginal = showingOriginalMessages.contains(node.message.id)
                                                Button {
                                                    if isShowingOriginal {
                                                        showingOriginalMessages.remove(node.message.id)
                                                    } else {
                                                        showingOriginalMessages.insert(node.message.id)
                                                    }
                                                } label: {
                                                    Label(
                                                        isShowingOriginal ? L("Show Translation") : L("Show Original"),
                                                        systemImage: isShowingOriginal ? "translate" : "text.bubble"
                                                    )
                                                }
                                            } else {
                                                Button {
                                                    translationTargetMessage = node.message
                                                    showSystemTranslation = true
                                                } label: {
                                                    Label(L("Translate"), systemImage: "translate")
                                                }
                                            }
                                            if let onForwardMessage {
                                                Button { onForwardMessage(node.message) } label: {
                                                    Label(L("Forward"), systemImage: "arrowshape.turn.up.right")
                                                }
                                            }
                                            if let onDeleteMessage {
                                                Divider()
                                                Button(L("Delete Email"), systemImage: "trash", role: .destructive) {
                                                    onDeleteMessage(node.message)
                                                }
                                            }
                                        })
                                    }
                                )
                            }
                        }
                    }
                    .padding(14)
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                    .nativeReactionContextMenu(
                        onReact: nil,
                        onReactionUsed: nil,
                        macItems: {
                            if thread.nodes.count == 1, let message = thread.nodes.first?.message {
                                var items: [ContextMenuItemSpec] = []
                                if let onForwardMessage {
                                    items.append(.action(title: L("Forward"), systemImage: "arrowshape.turn.up.right") {
                                        onForwardMessage(message)
                                    })
                                }
                                if let onDeleteMessage {
                                    if !items.isEmpty { items.append(.divider) }
                                    items.append(.action(title: L("Delete Email"), systemImage: "trash", isDestructive: true) {
                                        onDeleteMessage(message)
                                    })
                                }
                                return items
                            }
                            guard thread.nodes.count > 1, let onDeleteThread else { return [] }
                            return [.action(title: L("Delete Email Thread"), systemImage: "trash", isDestructive: true) {
                                onDeleteThread(thread.nodes.map(\.message))
                            }]
                        },
                        fallbackMenu: {
                            AnyView(Group {
                                if thread.nodes.count == 1, let message = thread.nodes.first?.message {
                                    if let onForwardMessage {
                                        Button { onForwardMessage(message) } label: {
                                            Label(L("Forward"), systemImage: "arrowshape.turn.up.right")
                                        }
                                    }
                                    if let onDeleteMessage {
                                        if onForwardMessage != nil { Divider() }
                                        Button(L("Delete Email"), systemImage: "trash", role: .destructive) {
                                            onDeleteMessage(message)
                                        }
                                    }
                                } else if thread.nodes.count > 1, let onDeleteThread {
                                    Button(L("Delete Email Thread"), systemImage: "trash", role: .destructive) {
                                        onDeleteThread(thread.nodes.map(\.message))
                                    }
                                }
                            })
                        }
                    )
                }
            }
            .padding(16)
        }
        .background {
            Color.clear
                .frame(width: 0, height: 0)
                .translationPresentation(
                    isPresented: $showSystemTranslation,
                    text: translationTargetMessage.map { translatableText(for: $0) } ?? ""
                )
        }
        .defaultScrollAnchor(.bottom)
    }
}

struct EmailExpansionButton: View {
    @Binding var isExpanded: Bool

    var body: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { isExpanded.toggle() }
        } label: {
            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isExpanded ? L("Collapse") : L("Expand"))
        .accessibilityLabel(isExpanded ? L("Collapse") : L("Expand"))
    }
}

/// Opaque card surface color used to fade out the bottom of collapsed email bodies.
private var emailCardFadeColor: Color {
    #if os(macOS)
    Color(nsColor: .controlBackgroundColor)
    #else
    Color(uiColor: .secondarySystemBackground)
    #endif
}

/// Renders plain-text bodies, collapsing only when full height exceeds collapsed height by >30%.
struct EmailPlainTextBodyView: View {
    let text: String
    private static let collapsedHeight: CGFloat = 200
    private static let expandRatio: CGFloat = 1.3
    @State private var fullHeight: CGFloat = 0
    @Binding var isExpanded: Bool
    @Binding var canExpand: Bool

    @AppStorage("collapseLongMessages") private var collapseLongMessages = true
    private var canToggle: Bool {
        collapseLongMessages && fullHeight > Self.collapsedHeight * Self.expandRatio
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Text(text)
                .font(.body)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(maxHeight: (canToggle && !isExpanded) ? Self.collapsedHeight : nil, alignment: .top)
                .clipped()
                .mask(
                    LinearGradient(
                        stops: (canToggle && !isExpanded)
                            ? [
                                .init(color: .black, location: 0.0),
                                .init(color: .black, location: 0.72),
                                .init(color: .clear, location: 1.0)
                            ]
                            : [.init(color: .black, location: 0.0), .init(color: .black, location: 1.0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .background(
                    Text(text)
                        .font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .background(
                            GeometryReader { geo in
                                Color.clear
                                    .onAppear { fullHeight = geo.size.height }
                                    .onChange(of: geo.size.height) { _, h in fullHeight = h }
                            }
                        )
                )

            if canToggle && !isExpanded {
                EmptyView()
            }
        }
        .onChange(of: canToggle, initial: true) { _, value in
            canExpand = value
        }
    }
}

/// Renders HTML email bodies safely inside a JS-disabled `WKWebView` that auto-sizes
/// to its content height and opens tapped links in the system browser.
struct EmailHTMLBodyView: View {
    let html: String
    private static let collapsedHeight: CGFloat = 200
    @State private var contentHeight: CGFloat = 200
    @Binding var isExpanded: Bool
    @Binding var canExpand: Bool

    static func looksLikeHTML(_ raw: String) -> Bool {
        let lower = raw.prefix(1500).lowercased()
        return lower.contains("<!doctype html")
            || lower.contains("<html")
            || lower.contains("<body")
            || lower.contains("<table")
            || (lower.contains("<div") && lower.contains("</div>"))
            || (lower.contains("<p") && lower.contains("</p>"))
            || lower.contains("<head")
    }

    @AppStorage("collapseLongMessages") private var collapseLongMessages = true
    private var canToggle: Bool {
        collapseLongMessages && contentHeight > Self.collapsedHeight * 1.3
    }

    private var displayHeight: CGFloat {
        if isExpanded || !canToggle {
            return min(max(contentHeight, 80), 4000)
        }
        return Self.collapsedHeight
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            EmailHTMLWebView(html: html, contentHeight: $contentHeight)
                .frame(maxWidth: .infinity)
                .frame(height: displayHeight)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            if canToggle && !isExpanded {
                EmptyView()
            }
        }
        .onChange(of: canToggle, initial: true) { _, value in
            canExpand = value
        }
    }
}

#if os(macOS)
/// Forwards scroll wheel events to the outer chat ScrollView so HTML emails never trap scrolling.
private final class NonScrollingEmailWKWebView: WKWebView {
    override func scrollWheel(with event: NSEvent) {
        if let parent = enclosingScrollView {
            parent.scrollWheel(with: event)
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }
}

private struct EmailHTMLWebView: NSViewRepresentable {
    let html: String
    @Binding var contentHeight: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(contentHeight: $contentHeight) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let webView = NonScrollingEmailWKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastHTML != html {
            context.coordinator.lastHTML = html
            webView.loadHTMLString(EmailHTMLWebViewHelper.wrappedHTML(html), baseURL: nil)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastHTML: String = ""
        @Binding var contentHeight: CGFloat

        init(contentHeight: Binding<CGFloat>) {
            _contentHeight = contentHeight
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            webView.evaluateJavaScript("Math.max(document.body.scrollHeight, document.documentElement.scrollHeight)") { [weak self] result, _ in
                if let height = result as? CGFloat, height > 0 {
                    DispatchQueue.main.async { self?.contentHeight = height + 16 }
                } else if let num = result as? NSNumber, num.doubleValue > 0 {
                    DispatchQueue.main.async { self?.contentHeight = CGFloat(num.doubleValue) + 16 }
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url {
                NSWorkspace.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }
}
#else
private struct EmailHTMLWebView: UIViewRepresentable {
    let html: String
    @Binding var contentHeight: CGFloat

    func makeCoordinator() -> Coordinator { Coordinator(contentHeight: $contentHeight) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastHTML != html {
            context.coordinator.lastHTML = html
            webView.loadHTMLString(EmailHTMLWebViewHelper.wrappedHTML(html), baseURL: nil)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastHTML: String = ""
        @Binding var contentHeight: CGFloat

        init(contentHeight: Binding<CGFloat>) {
            _contentHeight = contentHeight
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            webView.evaluateJavaScript("Math.max(document.body.scrollHeight, document.documentElement.scrollHeight)") { [weak self] result, _ in
                if let num = result as? NSNumber, num.doubleValue > 0 {
                    DispatchQueue.main.async { self?.contentHeight = CGFloat(num.doubleValue) + 16 }
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if navigationAction.navigationType == .linkActivated, let url = navigationAction.request.url {
                UIApplication.shared.open(url)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }
}
#endif

private enum EmailHTMLWebViewHelper {
    static func wrappedHTML(_ raw: String) -> String {
        let lower = raw.lowercased()
        let style = """
        <style>
          :root { color-scheme: light dark; }
          body { margin: 8px; font-family: -apple-system, BlinkMacSystemFont, sans-serif; word-wrap: break-word; }
          img { max-width: 100%; height: auto; }
        </style>
        """
        if lower.contains("<head") {
            return raw.replacingOccurrences(of: "</head>", with: "\(style)</head>", options: .caseInsensitive)
        }
        return "<!doctype html><html><head><meta charset=\"utf-8\">\(style)</head><body>\(raw)</body></html>"
    }
}
