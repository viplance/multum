import Foundation

/// Seeds a realistic multi-account, multi-messenger local workspace on first run
/// so users can explore all 8 messengers, multi-account WhatsApp, per-account
/// notification toggles, and Email sender grouping + reply-chain threading.
public enum DemoDataSeeder {
    public static func seedIfNeeded(store: SQLiteStore) async throws {
        let existing = try await store.fetchAccounts()
        guard existing.isEmpty else { return }
        try await seedDemoWorkspace(into: store)
    }

    public static func seedDemoWorkspace(into store: SQLiteStore) async throws {
        let now = Date()

        // 9 demo accounts across all 8 messengers, including 2 WhatsApp accounts
        let emailAccount = Account(
            providerID: .email,
            displayName: "Work Email (IMAP)",
            accountIdentifier: "alex@multum.app",
            notificationsEnabled: true,
            status: .connected,
            isDemo: true,
            config: ["imapHost": "imap.fastmail.com", "smtpHost": "smtp.fastmail.com"]
        )
        let telegramAccount = Account(
            providerID: .telegram,
            displayName: "Telegram Personal",
            accountIdentifier: "@alex_dev",
            notificationsEnabled: true,
            status: .connected,
            isDemo: true
        )
        let whatsappPersonal = Account(
            providerID: .whatsapp,
            displayName: "WhatsApp Personal",
            accountIdentifier: "+1 415 555 0142",
            notificationsEnabled: true,
            status: .connected,
            isDemo: true
        )
        let whatsappWork = Account(
            providerID: .whatsapp,
            displayName: "WhatsApp Work",
            accountIdentifier: "+1 415 555 0199",
            notificationsEnabled: false, // Demonstrates per-account toggle OFF
            status: .connected,
            isDemo: true
        )
        let facebookAccount = Account(
            providerID: .facebook,
            displayName: "Facebook Messenger",
            accountIdentifier: "alex.rivera",
            notificationsEnabled: true,
            status: .connected,
            isDemo: true
        )
        let linkedinAccount = Account(
            providerID: .linkedin,
            displayName: "LinkedIn",
            accountIdentifier: "alex-rivera-eng",
            notificationsEnabled: false,
            status: .connected,
            isDemo: true
        )
        let teamsAccount = Account(
            providerID: .teams,
            displayName: "Microsoft Teams (Acme)",
            accountIdentifier: "alex@acme.onmicrosoft.com",
            notificationsEnabled: true,
            status: .connected,
            isDemo: true
        )
        let zoomAccount = Account(
            providerID: .zoom,
            displayName: "Zoom Team Chat",
            accountIdentifier: "alex@acme.io",
            notificationsEnabled: true,
            status: .connected,
            isDemo: true
        )
        let googleChatAccount = Account(
            providerID: .googleChat,
            displayName: "Google Chat",
            accountIdentifier: "alex.rivera@gmail.com",
            notificationsEnabled: true,
            status: .connected,
            isDemo: true
        )

        let accounts = [
            emailAccount, telegramAccount, whatsappPersonal, whatsappWork,
            facebookAccount, linkedinAccount, teamsAccount, zoomAccount, googleChatAccount
        ]
        for acc in accounts {
            try await store.upsertAccount(acc)
        }

        // 1. Email grouped by sender (Elena Vance) with 2 separate reply chains
        let elenaConv = Conversation(
            accountID: emailAccount.id,
            providerID: .email,
            remoteID: "sender:elena.vance@acme.io",
            title: "Elena Vance",
            subtitle: "elena.vance@acme.io · 2 threads",
            senderAddress: "elena.vance@acme.io",
            isGroup: false,
            participantNames: ["Elena Vance", "Alex Rivera"],
            unreadCount: 1,
            lastMessageAt: now.addingTimeInterval(-120),
            lastMessagePreview: "Approved! Let's ship the macOS & iOS RC today.",
            isPinned: true
        )
        try await store.upsertConversation(elenaConv)

        let elenaMsg1 = Message(
            conversationID: elenaConv.id,
            accountID: emailAccount.id,
            providerID: .email,
            remoteID: "email-elena-1",
            senderID: "elena.vance@acme.io",
            senderName: "Elena Vance",
            senderAddress: "elena.vance@acme.io",
            body: "Hi Alex, can you share the final Q4 release checklist for Multum Chat?",
            subject: "Q4 Release Checklist",
            timestamp: now.addingTimeInterval(-7200),
            isOutgoing: false,
            emailMessageID: "<msg-101@acme.io>"
        )
        let elenaMsg2 = Message(
            conversationID: elenaConv.id,
            accountID: emailAccount.id,
            providerID: .email,
            remoteID: "email-elena-2",
            senderID: emailAccount.accountIdentifier,
            senderName: "You",
            senderAddress: "elena.vance@acme.io",
            body: "Sent it over! Developer ID signing, notarization, and iOS build are all green.",
            subject: "Re: Q4 Release Checklist",
            timestamp: now.addingTimeInterval(-3600),
            isOutgoing: true,
            emailMessageID: "<msg-102@multum.app>",
            inReplyToHeader: "<msg-101@acme.io>",
            referencesHeader: ["<msg-101@acme.io>"]
        )
        let elenaMsg3 = Message(
            conversationID: elenaConv.id,
            accountID: emailAccount.id,
            providerID: .email,
            remoteID: "email-elena-3",
            senderID: "elena.vance@acme.io",
            senderName: "Elena Vance",
            senderAddress: "elena.vance@acme.io",
            body: "Approved! Let's ship the macOS & iOS RC today.",
            subject: "Re: Q4 Release Checklist",
            timestamp: now.addingTimeInterval(-120),
            isOutgoing: false,
            emailMessageID: "<msg-103@acme.io>",
            inReplyToHeader: "<msg-102@multum.app>",
            referencesHeader: ["<msg-101@acme.io>", "<msg-102@multum.app>"]
        )
        let elenaMsg4 = Message(
            conversationID: elenaConv.id,
            accountID: emailAccount.id,
            providerID: .email,
            remoteID: "email-elena-4",
            senderID: "elena.vance@acme.io",
            senderName: "Elena Vance",
            senderAddress: "elena.vance@acme.io",
            body: "Also, please invite Design to tomorrow's Apple Neural Engine demo.",
            subject: "ANE Demo Invite",
            timestamp: now.addingTimeInterval(-900),
            isOutgoing: false,
            emailMessageID: "<msg-201@acme.io>"
        )

        // 2. Telegram Group Chat
        let tgGroup = Conversation(
            accountID: telegramAccount.id,
            providerID: .telegram,
            remoteID: "tg-group-swift",
            title: "Swift Apple Silicon Guild",
            subtitle: "Group · 142 members",
            isGroup: true,
            participantNames: ["Marco", "Kira", "Alex"],
            unreadCount: 2,
            lastMessageAt: now.addingTimeInterval(-300),
            lastMessagePreview: "Kira: SQLite WAL + FTS5 stays under 45 MB RAM!"
        )
        try await store.upsertConversation(tgGroup)

        let tgMsg1 = Message(
            conversationID: tgGroup.id,
            accountID: telegramAccount.id,
            providerID: .telegram,
            remoteID: "tg-m1",
            senderID: "marco",
            senderName: "Marco",
            body: "Did anyone test FoundationModels on Apple Silicon yet?",
            timestamp: now.addingTimeInterval(-1500),
            isOutgoing: false
        )
        let tgMsg2 = Message(
            conversationID: tgGroup.id,
            accountID: telegramAccount.id,
            providerID: .telegram,
            remoteID: "tg-m2",
            senderID: "kira",
            senderName: "Kira",
            body: "SQLite WAL + FTS5 stays under 45 MB RAM and local ANE summaries run instantaneously.",
            timestamp: now.addingTimeInterval(-300),
            isOutgoing: false,
            replyToMessageID: "tg-m1"
        )

        // 3. WhatsApp Personal
        let waPersonalConv = Conversation(
            accountID: whatsappPersonal.id,
            providerID: .whatsapp,
            remoteID: "wa-p-sofia",
            title: "Sofia",
            subtitle: "WhatsApp Personal",
            isGroup: false,
            participantNames: ["Sofia"],
            unreadCount: 1,
            lastMessageAt: now.addingTimeInterval(-480),
            lastMessagePreview: "Are we still on for coffee at 6pm?"
        )
        try await store.upsertConversation(waPersonalConv)
        let waPHistory: [Message] = (0..<24).map { idx in
            let outgoing = idx % 2 == 1
            return Message(
                conversationID: waPersonalConv.id,
                accountID: whatsappPersonal.id,
                providerID: .whatsapp,
                remoteID: "wa-p-hist-\(idx)",
                senderID: outgoing ? "me" : "sofia",
                senderName: outgoing ? "You" : "Sofia",
                body: idx % 3 == 0
                    ? "Checking multi-line message layout and scroll stability for message #\(idx) with enough words to wrap across lines."
                    : "Quick update #\(idx)",
                timestamp: now.addingTimeInterval(-Double(3000 - idx * 90)),
                isOutgoing: outgoing
            )
        }
        let waPMsg = Message(
            conversationID: waPersonalConv.id,
            accountID: whatsappPersonal.id,
            providerID: .whatsapp,
            remoteID: "wa-p-1",
            senderID: "sofia",
            senderName: "Sofia",
            body: "Are we still on for coffee at 6pm?",
            timestamp: now.addingTimeInterval(-480),
            isOutgoing: false
        )

        // 4. WhatsApp Work (2nd WhatsApp account, notifications OFF)
        let waWorkConv = Conversation(
            accountID: whatsappWork.id,
            providerID: .whatsapp,
            remoteID: "wa-w-ops",
            title: "Vendor Support Group",
            subtitle: "Group · WhatsApp Work (Muted)",
            isGroup: true,
            participantNames: ["Logistics", "Ops", "Alex"],
            unreadCount: 0,
            lastMessageAt: now.addingTimeInterval(-1800),
            lastMessagePreview: "Hardware shipment cleared customs."
        )
        try await store.upsertConversation(waWorkConv)
        let waWMsg = Message(
            conversationID: waWorkConv.id,
            accountID: whatsappWork.id,
            providerID: .whatsapp,
            remoteID: "wa-w-1",
            senderID: "ops",
            senderName: "Ops Desk",
            body: "Hardware shipment cleared customs. Tracking updated locally.",
            timestamp: now.addingTimeInterval(-1800),
            isOutgoing: false
        )

        // 5. Facebook Messenger
        let fbConv = Conversation(
            accountID: facebookAccount.id,
            providerID: .facebook,
            remoteID: "fb-family",
            title: "Family Weekend Trip",
            subtitle: "Group · Messenger",
            isGroup: true,
            participantNames: ["Mom", "Dad", "Alex"],
            unreadCount: 0,
            lastMessageAt: now.addingTimeInterval(-3200),
            lastMessagePreview: "Booked the cabin near the lake!"
        )
        try await store.upsertConversation(fbConv)
        let fbMsg = Message(
            conversationID: fbConv.id,
            accountID: facebookAccount.id,
            providerID: .facebook,
            remoteID: "fb-1",
            senderID: "mom",
            senderName: "Mom",
            body: "Booked the cabin near the lake! Call me when you're home.",
            timestamp: now.addingTimeInterval(-3200),
            isOutgoing: false
        )

        // 6. LinkedIn
        let liConv = Conversation(
            accountID: linkedinAccount.id,
            providerID: .linkedin,
            remoteID: "li-recruiter",
            title: "Daniel Cho",
            subtitle: "Staff iOS Architect @ Studio",
            isGroup: false,
            participantNames: ["Daniel Cho"],
            unreadCount: 1,
            lastMessageAt: now.addingTimeInterval(-4200),
            lastMessagePreview: "Loved your talk on local-first Swift apps."
        )
        try await store.upsertConversation(liConv)
        let liMsg = Message(
            conversationID: liConv.id,
            accountID: linkedinAccount.id,
            providerID: .linkedin,
            remoteID: "li-1",
            senderID: "daniel",
            senderName: "Daniel Cho",
            body: "Loved your talk on local-first Swift apps. Would love to connect next week.",
            timestamp: now.addingTimeInterval(-4200),
            isOutgoing: false
        )

        // 7. Microsoft Teams
        let teamsConv = Conversation(
            accountID: teamsAccount.id,
            providerID: .teams,
            remoteID: "teams-eng",
            title: "Core Platform Standup",
            subtitle: "Group · Microsoft Teams",
            isGroup: true,
            participantNames: ["Priya", "Liam", "Alex"],
            unreadCount: 0,
            lastMessageAt: now.addingTimeInterval(-5400),
            lastMessagePreview: "Priya: Let's start a quick video huddle in 5 min."
        )
        try await store.upsertConversation(teamsConv)
        let teamsMsg = Message(
            conversationID: teamsConv.id,
            accountID: teamsAccount.id,
            providerID: .teams,
            remoteID: "teams-1",
            senderID: "priya",
            senderName: "Priya",
            body: "Let's start a quick video huddle in 5 min to review the Slack plugin SPI.",
            timestamp: now.addingTimeInterval(-5400),
            isOutgoing: false
        )

        // 8. Zoom Team Chat
        let zoomConv = Conversation(
            accountID: zoomAccount.id,
            providerID: .zoom,
            remoteID: "zoom-design",
            title: "Design Review",
            subtitle: "Group · Zoom Chat",
            isGroup: true,
            participantNames: ["Nadia", "Alex"],
            unreadCount: 0,
            lastMessageAt: now.addingTimeInterval(-6400),
            lastMessagePreview: "New tripled-M app icon looks awesome!"
        )
        try await store.upsertConversation(zoomConv)
        let zoomMsg = Message(
            conversationID: zoomConv.id,
            accountID: zoomAccount.id,
            providerID: .zoom,
            remoteID: "zoom-1",
            senderID: "nadia",
            senderName: "Nadia",
            body: "New tripled-M app icon looks awesome! Ready for export.",
            timestamp: now.addingTimeInterval(-6400),
            isOutgoing: false
        )

        // 9. Google Chat
        let gcConv = Conversation(
            accountID: googleChatAccount.id,
            providerID: .googleChat,
            remoteID: "gc-launch",
            title: "Launch Readiness",
            subtitle: "Space · Google Chat",
            isGroup: true,
            participantNames: ["Sam", "Alex"],
            unreadCount: 1,
            lastMessageAt: now.addingTimeInterval(-2200),
            lastMessagePreview: "Sam: All smoke checks passed on macOS 27 and iOS 27."
        )
        try await store.upsertConversation(gcConv)
        let gcMsg = Message(
            conversationID: gcConv.id,
            accountID: googleChatAccount.id,
            providerID: .googleChat,
            remoteID: "gc-1",
            senderID: "sam",
            senderName: "Sam",
            body: "All smoke checks passed on macOS and iOS. Ready to tag v1.0!",
            timestamp: now.addingTimeInterval(-2200),
            isOutgoing: false
        )

        try await store.upsertMessages(
            [
                elenaMsg1, elenaMsg2, elenaMsg3, elenaMsg4,
                tgMsg1, tgMsg2,
            ] + waPHistory + [
                waPMsg, waWMsg,
                fbMsg, liMsg, teamsMsg, zoomMsg, gcMsg
            ]
        )
    }
}
