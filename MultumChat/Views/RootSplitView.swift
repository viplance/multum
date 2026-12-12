import SwiftUI
import MultumCore

struct RootSplitView: View {
    @Environment(AppState.self) private var appState
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        @Bindable var state = appState

        NavigationSplitView(columnVisibility: $columnVisibility) {
            ChatSidebarView()
                .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 400)
        } detail: {
            if let conversation = appState.selectedConversation {
                ChatDetailView(conversation: conversation)
            } else if appState.accounts.isEmpty {
                ContentUnavailableView {
                    Label("No Accounts Connected", systemImage: "person.crop.circle.badge.plus")
                } description: {
                    Text("Add your Email, Telegram, WhatsApp, Teams, Zoom, LinkedIn, Facebook, or Google Chat accounts to get started.")
                } actions: {
                    Button("Add First Account") {
                        appState.isSettingsPresented = true
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                ContentUnavailableView {
                    Label("Select a Conversation", systemImage: "bubble.left.and.bubble.right.fill")
                } description: {
                    Text("Choose a personal chat, group, or grouped email sender from the left sidebar.")
                } actions: {
                    Button("Open Settings & Accounts") {
                        appState.isSettingsPresented = true
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .sheet(isPresented: $state.isSettingsPresented) {
            SettingsView()
                .environment(appState)
                #if os(macOS)
                .frame(minWidth: 640, minHeight: 520)
                #endif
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
        .background {
            WebBridgeHostView(bridge: appState.webBridge)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(0.001)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
