import Foundation
import MultumCore

/// Providers with a local transport may use a web sign-in without using DOM sync.
public protocol LocalClientProvider: MessengerProvider {}

public protocol NativeAttachmentDownloading: MessengerProvider {
    func downloadAttachment(account: Account, attachment: MessageAttachment, credentials: AccountCredentials) async throws -> String
}

