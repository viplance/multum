import Foundation
import UserNotifications

public struct NotificationDispatchResult: Sendable, Equatable {
    public let delivered: Bool
    public let reason: String
}

/// Dispatches local OS notifications while strictly honoring per-account
/// `notificationsEnabled` toggles.
public actor NotificationCoordinator {
    public private(set) var deliveredCount: Int = 0
    public private(set) var suppressedCount: Int = 0
    private let allowSystemCenter: Bool

    public init(allowSystemCenter: Bool = true) {
        self.allowSystemCenter = allowSystemCenter
    }

    public func requestAuthorizationIfAvailable() async {
        guard allowSystemCenter, Bundle.main.bundleIdentifier != nil else { return }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
    }

    @discardableResult
    public func notifyIfAllowed(
        account: Account,
        conversation: Conversation,
        message: Message,
        providerName: String
    ) async -> NotificationDispatchResult {
        guard !message.isOutgoing else {
            return NotificationDispatchResult(delivered: false, reason: "Outgoing message")
        }

        guard account.notificationsEnabled else {
            suppressedCount += 1
            return NotificationDispatchResult(
                delivered: false,
                reason: "Notifications disabled for account \(account.displayName)"
            )
        }

        deliveredCount += 1

        if allowSystemCenter, Bundle.main.bundleIdentifier != nil {
            let content = UNMutableNotificationContent()
            content.title = "\(conversation.title) · \(providerName)"
            if account.displayName != providerName {
                content.subtitle = account.displayName
            }
            content.body = message.body
            content.sound = .default
            content.threadIdentifier = conversation.id.uuidString

            let request = UNNotificationRequest(
                identifier: "multum-\(message.id.uuidString)",
                content: content,
                trigger: nil
            )
            try? await UNUserNotificationCenter.current().add(request)
        }

        return NotificationDispatchResult(delivered: true, reason: "Delivered")
    }
}
