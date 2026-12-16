import Foundation

/// Optional receipt refresh, independent of new messages or conversation activity.
public protocol MessageReceiptRefreshing: MessengerProvider {
    func refreshMessageReceipts(account: Account, conversation: Conversation, messages: [Message],
                                credentials: AccountCredentials) async throws -> [Message]
}
