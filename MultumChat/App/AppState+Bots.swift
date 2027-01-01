import Foundation
import MultumCore
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

@MainActor
extension AppState {
    public func pressBotButton(
        conversation: Conversation,
        message: Message,
        button: MessageButton
    ) async {
        guard let account = accounts.first(where: { $0.id == conversation.accountID }) else { return }
        switch button.kind {
        case .callback:
            guard let dataBase64 = button.data, !dataBase64.isEmpty else { return }
            do {
                let answer = try await nativeProtocols.pressTelegramCallbackButton(
                    account: account,
                    conversation: conversation,
                    message: message,
                    dataBase64: dataBase64
                )
                if let text = answer.message, !text.isEmpty {
                    botAlertMessage = text
                }
                if let urlStr = answer.url, let url = URL(string: urlStr) {
                    #if os(macOS)
                    NSWorkspace.shared.open(url)
                    #elseif os(iOS)
                    await UIApplication.shared.open(url)
                    #endif
                }
            } catch {
                botAlertMessage = "Bot button error: \(error.localizedDescription)"
            }
        case .webApp:
            do {
                let session = try await nativeProtocols.requestTelegramWebView(
                    account: account,
                    conversation: conversation,
                    url: button.url ?? ""
                )
                guard self.account(for: account.id) != nil else { return }
                if let webURL = URL(string: session.url) {
                    activeTelegramWebApp = TelegramWebAppRequest(
                        title: button.text.isEmpty ? conversation.title : button.text,
                        url: webURL,
                        botRemoteID: conversation.remoteID,
                        accountID: account.id
                    )
                }
            } catch {
                botAlertMessage = "Could not open Web App: \(error.localizedDescription)"
            }
        case .url:
            guard let urlStr = button.url, let url = URL(string: urlStr) else { return }
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #elseif os(iOS)
            await UIApplication.shared.open(url)
            #endif
        case .reply:
            await sendMessage(text: button.text, targetConversation: conversation)
        case .switchInline, .unsupported:
            break
        }
    }

    public func openBotMenuWebApp(conversation: Conversation) async {
        guard let account = accounts.first(where: { $0.id == conversation.accountID }),
              account.providerID == .telegram else { return }
        do {
            let menuBtn = try await nativeProtocols.getTelegramBotMenuButton(
                account: account,
                conversation: conversation
            )
            let session = try await nativeProtocols.requestTelegramWebView(
                account: account,
                conversation: conversation,
                url: menuBtn?.url ?? ""
            )
            guard self.account(for: account.id) != nil else { return }
            if let webURL = URL(string: session.url) {
                activeTelegramWebApp = TelegramWebAppRequest(
                    title: menuBtn?.text?.isEmpty == false ? (menuBtn?.text ?? conversation.title) : conversation.title,
                    url: webURL,
                    botRemoteID: conversation.remoteID,
                    accountID: account.id
                )
            }
        } catch {
            botAlertMessage = "Could not open Bot Web App: \(error.localizedDescription)"
        }
    }

}
