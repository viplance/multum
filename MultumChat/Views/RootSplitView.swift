import SwiftUI
import MultumCore

struct RootSplitView: View {
    @Environment(AppState.self) private var appState
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    var body: some View {
        @Bindable var state = appState

        Group {
            #if os(macOS)
            // The window's minimum size belongs to the workspace, not the selected chat.
            // GeometryReader consumes the available space without forwarding a child's
            // changing ideal/minimum height to the scene's window constraints.
            GeometryReader { _ in
                navigationContent
            }
            .frame(minWidth: 760, minHeight: 480)
            #else
            navigationContent
            #endif
        }
        .sheet(isPresented: $state.isSettingsPresented) {
            SettingsView()
                .environment(appState)
                #if os(macOS)
                .frame(minWidth: 640, minHeight: 520)
                #endif
        }
        #if os(iOS)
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
        }
        .onChange(of: appState.callCoordinator.activeSession) { _, newSession in
            if let newSession {
                CallWindowController.shared.show(session: newSession, appState: appState)
            } else {
                CallWindowController.shared.close()
            }
        }
        #endif
        .background {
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

    private var navigationContent: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            ChatSidebarView()
                .navigationSplitViewColumnWidth(min: 280, ideal: 320, max: 400)
        } detail: {
            Group {
                if let conversation = appState.selectedConversation {
                    ChatDetailView(conversation: conversation)
                        .id(conversation.id)
                } else if !appState.hasCompletedInitialLoad {
                    ProgressView("Loading chats...")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                    ContentUnavailableView(
                        "Select chat on left panel",
                        systemImage: "bubble.left.and.bubble.right.fill"
                    )
                }
            }
            .navigationTitle("")
        }
    }

}
