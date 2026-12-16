import Foundation
import MultumCore

/// Providers with a local transport may use a web sign-in without using DOM sync.
public protocol LocalClientProvider: MessengerProvider {}

public protocol NativeAttachmentDownloading: MessengerProvider {
    func downloadAttachment(account: Account, attachment: MessageAttachment, credentials: AccountCredentials) async throws -> String
}

public protocol OlderMessagesLoading: MessengerProvider {
    func loadOlderMessages(
        account: Account,
        conversation: Conversation,
        before oldestMessage: Message?,
        credentials: AccountCredentials
    ) async throws -> [Message]
}


/// Optional hook to invalidate account-local caches before an explicit history refresh.
public protocol AccountHistoryRefreshPreparing: MessengerProvider {
    func prepareForHistoryRefresh(account: Account) async
}
