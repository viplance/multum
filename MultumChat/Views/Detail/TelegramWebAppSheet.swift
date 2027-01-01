import SwiftUI
import WebKit
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

public struct TelegramWebAppRequest: Identifiable, Sendable {
    public let id = UUID()
    public let title: String
    public let url: URL
    public let botRemoteID: String
    public let accountID: UUID

    public init(title: String, url: URL, botRemoteID: String, accountID: UUID) {
        self.title = title
        self.url = url
        self.botRemoteID = botRemoteID
        self.accountID = accountID
    }
}

struct TelegramWebAppSheet: View {
    let request: TelegramWebAppRequest
    var onClose: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var reloadToken = UUID()
    @State private var isHoveringClose = false

    private func close() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                #if os(macOS)
                Button(action: close) {
                    ZStack {
                        Circle()
                            .fill(Color(red: 1.0, green: 0.37, blue: 0.34))
                            .frame(width: 14, height: 14)
                        Image(systemName: "xmark")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(Color.black.opacity(isHoveringClose ? 0.65 : 0.0))
                    }
                    .contentShape(Rectangle().size(width: 22, height: 22))
                }
                .buttonStyle(.plain)
                .onHover { isHoveringClose = $0 }
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(L("Close"))
                #else
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 32)
                        .background(Color.secondary.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel(L("Close"))
                #endif

                Image(systemName: "app.connected.to.app.below.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.blue)
                Text(request.title)
                    .font(.headline)
                    .lineLimit(1)
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer(minLength: 0)
                Button {
                    loadError = nil
                    reloadToken = UUID()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help(L("Reload Web App"))

                Button {
                    openExternally(request.url)
                } label: {
                    Image(systemName: "safari")
                }
                .buttonStyle(.borderless)
                .help(L("Open in Browser"))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(.bar)

            Divider()

            ZStack {
                TelegramWebAppWebView(
                    url: request.url,
                    reloadToken: reloadToken,
                    isLoading: $isLoading,
                    loadError: $loadError
                )
                if let loadError {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text(L("Could not load Web App"))
                            .font(.headline)
                        Text(loadError)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                        Button(L("Try Again")) {
                            self.loadError = nil
                            reloadToken = UUID()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.regularMaterial)
                }
            }
        }
        #if os(macOS)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        #endif
    }

    private func openExternally(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #elseif os(iOS)
        UIApplication.shared.open(url)
        #endif
    }
}

#if os(macOS)
@MainActor
final class TelegramWebAppWindowController: NSObject, NSWindowDelegate {
    static let shared = TelegramWebAppWindowController()

    private var window: NSWindow?
    private var contentController: NSViewController?
    private var currentRequestID: UUID?
    private var currentAccountID: UUID?
    private var onClose: (() -> Void)?

    func show(
        request: TelegramWebAppRequest,
        layoutDirection: LayoutDirection = .leftToRight,
        onClose: @escaping () -> Void
    ) {
        self.onClose = onClose
        if let existing = window, currentRequestID == request.id {
            existing.makeKeyAndOrderFront(nil)
            return
        }
        currentRequestID = request.id
        currentAccountID = request.accountID
        let view = TelegramWebAppSheet(request: request) { [weak self] in
            self?.close()
        }
        .environment(\.layoutDirection, layoutDirection)
        let hostingController = NSHostingController(rootView: view)
        hostingController.sizingOptions = []
        hostingController.safeAreaRegions = []

        if let existing = window {
            let container = NSView(frame: existing.contentView?.bounds ?? .zero)
            container.autoresizingMask = [.width, .height]
            hostingController.view.frame = container.bounds
            hostingController.view.autoresizingMask = [.width, .height]
            container.addSubview(hostingController.view)
            existing.contentView = container
            contentController = hostingController
            existing.title = request.title
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let visibleFrame = NSScreen.main?.visibleFrame
        let maxWidth = visibleFrame.map { max(320, $0.width - 40) } ?? 420
        let maxHeight = visibleFrame.map { max(280, $0.height - 40) } ?? 700
        let initialSize = NSSize(
            width: min(420, maxWidth),
            height: min(700, maxHeight)
        )
        let win = NSWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        let container = NSView(frame: NSRect(origin: .zero, size: initialSize))
        container.autoresizingMask = [.width, .height]
        hostingController.view.frame = container.bounds
        hostingController.view.autoresizingMask = [.width, .height]
        container.addSubview(hostingController.view)
        win.contentView = container
        contentController = hostingController
        win.title = request.title
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.titlebarSeparatorStyle = .none
        win.standardWindowButton(.closeButton)?.isHidden = true
        win.standardWindowButton(.miniaturizeButton)?.isHidden = true
        win.standardWindowButton(.zoomButton)?.isHidden = true
        win.isMovableByWindowBackground = true
        win.setContentSize(initialSize)
        win.contentMinSize = NSSize(width: 320, height: 280)
        win.center()
        win.delegate = self
        win.isReleasedWhenClosed = false
        window = win
        win.makeKeyAndOrderFront(nil)
    }

    func closeIfAccount(_ accountID: UUID) {
        guard currentAccountID == accountID else { return }
        close()
    }

    func close() {
        guard let win = window else { return }
        window = nil
        contentController = nil
        currentRequestID = nil
        currentAccountID = nil
        win.delegate = nil
        win.close()
        let callback = onClose
        onClose = nil
        callback?()
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        contentController = nil
        currentRequestID = nil
        currentAccountID = nil
        let callback = onClose
        onClose = nil
        callback?()
    }
}

private struct TelegramWebAppWebView: NSViewRepresentable {
    let url: URL
    let reloadToken: UUID
    @Binding var isLoading: Bool
    @Binding var loadError: String?

    func makeCoordinator() -> Coordinator {
        Coordinator(isLoading: $isLoading, loadError: $loadError)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        context.coordinator.lastReloadToken = reloadToken
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastReloadToken = reloadToken
            webView.load(URLRequest(url: url))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        @Binding var isLoading: Bool
        @Binding var loadError: String?
        var lastReloadToken: UUID?

        init(isLoading: Binding<Bool>, loadError: Binding<String?>) {
            _isLoading = isLoading
            _loadError = loadError
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            isLoading = true
            loadError = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoading = false
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            isLoading = false
            loadError = error.localizedDescription
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            isLoading = false
            loadError = error.localizedDescription
        }
    }
}
#elseif os(iOS)
private struct TelegramWebAppWebView: UIViewRepresentable {
    let url: URL
    let reloadToken: UUID
    @Binding var isLoading: Bool
    @Binding var loadError: String?

    func makeCoordinator() -> Coordinator {
        Coordinator(isLoading: $isLoading, loadError: $loadError)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        context.coordinator.lastReloadToken = reloadToken
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        if context.coordinator.lastReloadToken != reloadToken {
            context.coordinator.lastReloadToken = reloadToken
            webView.load(URLRequest(url: url))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        @Binding var isLoading: Bool
        @Binding var loadError: String?
        var lastReloadToken: UUID?

        init(isLoading: Binding<Bool>, loadError: Binding<String?>) {
            _isLoading = isLoading
            _loadError = loadError
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            isLoading = true
            loadError = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            isLoading = false
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            isLoading = false
            loadError = error.localizedDescription
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            isLoading = false
            loadError = error.localizedDescription
        }
    }
}
#endif
