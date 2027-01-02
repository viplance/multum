import SwiftUI
import MultumCore
#if os(macOS)
import AppKit
#endif

struct RootSplitView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var showInitialSpinner = false
    @State private var initialSpinnerShownAt: Date?
    @State private var initialSpinnerHideTask: Task<Void, Never>?

    var body: some View {
        @Bindable var state = appState

        Group {
            #if os(macOS)
            navigationContent
                .frame(minWidth: 760, minHeight: 480)
            #else
            navigationContent
            #endif
        }
        #if os(iOS)
        .sheet(isPresented: $state.isSettingsPresented) {
            SettingsView()
                .environment(appState)
        }
        #endif
        #if os(iOS)
        .sheet(item: $state.activeTelegramWebApp) { request in
            TelegramWebAppSheet(request: request)
        }
        .sheet(item: Binding(
            get: { appState.callCoordinator.activeSession },
            set: { newValue in
                if newValue == nil {
                    appState.callCoordinator.endCall()
                }
            }
        )) { session in
            CallOverlayView(session: session)
                .environment(appState)
        }
        #else
        .onAppear {
            if let session = appState.callCoordinator.activeSession {
                CallWindowController.shared.show(session: session, appState: appState)
            }
            if let request = appState.activeTelegramWebApp {
                TelegramWebAppWindowController.shared.show(request: request, layoutDirection: layoutDirection) { [weak appState] in
                    if appState?.activeTelegramWebApp?.id == request.id {
                        appState?.activeTelegramWebApp = nil
                    }
                }
            }
        }
        .onChange(of: appState.callCoordinator.activeSession) { _, newSession in
            if let newSession {
                CallWindowController.shared.show(session: newSession, appState: appState)
            } else {
                CallWindowController.shared.close()
            }
        }
        .onChange(of: appState.activeTelegramWebApp?.id) { _, _ in
            if let request = appState.activeTelegramWebApp {
                TelegramWebAppWindowController.shared.show(request: request, layoutDirection: layoutDirection) { [weak appState] in
                    if appState?.activeTelegramWebApp?.id == request.id {
                        appState?.activeTelegramWebApp = nil
                    }
                }
            } else {
                TelegramWebAppWindowController.shared.close()
            }
        }
        #endif
        .background {
            ZStack {
                #if os(macOS)
                SplitViewBoundsGuard()
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                #endif
                Color.clear
                    .frame(width: 1, height: 1)
                    .overlay(alignment: .topLeading) {
                        WebBridgeHostView(bridge: appState.webBridge)
                            .frame(width: 1024, height: 768)
                    }
                    .clipped()
                    .opacity(0.001)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
    }

    private var navigationContent: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            ChatSidebarView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id(columnVisibility == .detailOnly ? "sidebar-hidden" : "sidebar-visible")
                .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 400)
        } detail: {
            Group {
                if let opening = appState.openingPersonalConversation {
                    OpeningPersonalChatView(conversation: opening)
                        .id(opening.id)
                } else if let conversation = appState.selectedConversation {
                    ChatDetailView(conversation: conversation)
                        .id(conversation.id)
                } else if !appState.hasCompletedInitialLoad || showInitialSpinner {
                    MultumSpinnerView(height: 36, showsTrack: true)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onAppear {
                            if initialSpinnerShownAt == nil {
                                showInitialSpinner = true
                                initialSpinnerShownAt = Date()
                            }
                        }
                        .onChange(of: appState.hasCompletedInitialLoad) { _, completed in
                            guard completed, initialSpinnerHideTask == nil else { return }
                            let cycle = MultumSpinnerView.cycleDuration
                            let elapsed = Date().timeIntervalSince(initialSpinnerShownAt ?? Date())
                            let remainder = elapsed.truncatingRemainder(dividingBy: cycle)
                            let delay = max(0, cycle * 0.95 - remainder)
                            initialSpinnerHideTask = Task { @MainActor in
                                try? await Task.sleep(for: .seconds(delay))
                                guard !Task.isCancelled else { return }
                                showInitialSpinner = false
                                initialSpinnerHideTask = nil
                            }
                        }
                } else if appState.accounts.isEmpty {
                    ContentUnavailableView {
                        Label("No Accounts Connected", systemImage: "person.crop.circle.badge.plus")
                    } description: {
                        Text("Add your Email, Telegram, WhatsApp, Teams, Zoom, LinkedIn, Facebook, or Google Chat accounts to get started.")
                    } actions: {
                        Button(L("Add First Account")) {
                            appState.isSettingsPresented = true
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    ContentUnavailableView(
                        L("Select chat on left panel"),
                        systemImage: "bubble.left.and.bubble.right.fill"
                    )
                }
            }
            .navigationTitle("")
        }
    }

}

private struct OpeningPersonalChatView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.layoutDirection) private var layoutDirection
    let conversation: Conversation

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                let descriptor = appState.registry.descriptor(for: conversation.providerID)
                Image(systemName: descriptor?.sfSymbolName ?? "person.crop.circle")
                    .font(.title2)
                    .foregroundStyle(Color(hex: descriptor?.brandColorHex ?? "#3B82F6"))
                VStack(alignment: .leading, spacing: 3) {
                    Text(conversation.title).font(.headline)
                    if let descriptor {
                        Text(descriptor.displayName).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            .padding()
            .accessibilityIdentifier("opening-personal-chat-header")
            Divider()
            Group {
                if let error = appState.personalConversationOpeningError {
                    ContentUnavailableView {
                        Label(L("Could not open chat"), systemImage: "exclamationmark.bubble")
                    } description: {
                        Text(error)
                    } actions: {
                        Button(L("Try again")) { Task { await appState.retryOpeningPersonalConversation() } }
                        Button(L("Back")) { Task { await appState.cancelOpeningPersonalConversation() } }
                    }
                } else {
                    MultumSpinnerView(height: 36, showsTrack: true)
                        .accessibilityIdentifier("opening-personal-chat-progress")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

#if os(macOS)
/// Prevents SwiftUI's underlying `NSSplitView` from expanding beyond `window.contentView.bounds`
/// (e.g. after context menu actions or dynamic banner/message updates).
private struct SplitViewBoundsGuard: NSViewRepresentable {
    func makeNSView(context: Context) -> GuardNSView {
        GuardNSView()
    }

    func updateNSView(_ nsView: GuardNSView, context: Context) {
        nsView.attachIfNeeded()
    }

    final class GuardNSView: NSView {
        private weak var observedSplitView: NSSplitView?
        private weak var observedContentView: NSView?
        private var observedViewIDs: Set<ObjectIdentifier> = []
        private var observers: [NSObjectProtocol] = []
        private var isClamping = false

        deinit {
            tearDownObservers()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachIfNeeded()
        }

        override func layout() {
            super.layout()
            attachIfNeeded()
            clampSplitViewFrame()
        }

        func attachIfNeeded() {
            guard let contentView = window?.contentView,
                  let splitView = Self.findSplitView(in: contentView)
            else {
                return
            }
            if observedSplitView !== splitView || observedContentView !== contentView {
                tearDownObservers()
                observedContentView = contentView
                observedSplitView = splitView
            }

            var viewsToObserve: [NSView] = [contentView]
            var cur: NSView? = splitView
            while let v = cur, v !== contentView {
                viewsToObserve.append(v)
                cur = v.superview
            }
            for wrapper in splitView.arrangedSubviews {
                Self.collectContainerViews(in: wrapper, into: &viewsToObserve)
            }

            let center = NotificationCenter.default
            for view in viewsToObserve {
                let id = ObjectIdentifier(view)
                guard !observedViewIDs.contains(id) else { continue }
                observedViewIDs.insert(id)
                view.postsFrameChangedNotifications = true
                observers.append(
                    center.addObserver(
                        forName: NSView.frameDidChangeNotification,
                        object: view,
                        queue: .main
                    ) { [weak self] _ in
                        MainActor.assumeIsolated {
                            self?.clampSplitViewFrame()
                        }
                    }
                )
            }
            clampSplitViewFrame()
        }

        private func clampSplitViewFrame() {
            guard !isClamping,
                  let contentView = observedContentView,
                  let splitView = observedSplitView
            else {
                return
            }
            let targetBounds = contentView.bounds
            guard targetBounds.width > 0, targetBounds.height > 0 else { return }

            isClamping = true
            defer { isClamping = false }

            var chain: [NSView] = []
            var cur: NSView? = splitView
            while let v = cur, v !== contentView {
                chain.append(v)
                cur = v.superview
            }

            var changed = false
            for view in chain.reversed() {
                let desired = view.superview?.bounds ?? targetBounds
                if view.frame != desired {
                    view.autoresizingMask = [.width, .height]
                    view.frame = desired
                    changed = true
                }
            }
            for wrapper in splitView.arrangedSubviews {
                if wrapper.frame.height != splitView.bounds.height || wrapper.frame.minY != 0 {
                    var f = wrapper.frame
                    f.origin.y = 0
                    f.size.height = splitView.bounds.height
                    wrapper.frame = f
                    changed = true
                }
                var descendants: [NSView] = []
                Self.collectContainerViews(in: wrapper, into: &descendants)
                for child in descendants where child !== wrapper {
                    guard let superBounds = child.superview?.bounds,
                          superBounds.width > 0, superBounds.height > 0 else { continue }
                    if child.frame.height > superBounds.height + 1 || child.frame.minY < -1 {
                        child.autoresizingMask = [.width, .height]
                        child.frame = superBounds
                        changed = true
                    }
                }
            }
            if changed {
                splitView.adjustSubviews()
            }
        }

        private func tearDownObservers() {
            let center = NotificationCenter.default
            for token in observers {
                center.removeObserver(token)
            }
            observers.removeAll()
            observedViewIDs.removeAll()
        }

        private static func collectContainerViews(in view: NSView, into result: inout [NSView]) {
            result.append(view)
            // Never descend into NSScrollView's clip/document views.
            if view is NSScrollView {
                return
            }
            for subview in view.subviews {
                collectContainerViews(in: subview, into: &result)
            }
        }

        private static func findSplitView(in view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView {
                return split
            }
            for subview in view.subviews {
                if let found = findSplitView(in: subview) {
                    return found
                }
            }
            return nil
        }
    }
}
#endif
