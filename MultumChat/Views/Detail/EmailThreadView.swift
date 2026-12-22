import SwiftUI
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

                                    if EmailHTMLBodyView.looksLikeHTML(node.message.body) {
                                        EmailHTMLBodyView(html: node.message.body)
                                    } else {
                                        Text(node.message.body)
                                            .font(.body)
                                            .textSelection(.enabled)
                                    }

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

/// Renders HTML email bodies safely inside a JS-disabled `WKWebView` that auto-sizes
/// to its content height and opens tapped links in the system browser.
struct EmailHTMLBodyView: View {
    let html: String
    @State private var contentHeight: CGFloat = 220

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

    var body: some View {
        EmailHTMLWebView(html: html, contentHeight: $contentHeight)
            .frame(maxWidth: .infinity)
            .frame(height: min(max(contentHeight, 80), 4000))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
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
