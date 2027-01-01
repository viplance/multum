import Foundation
import UniformTypeIdentifiers
import OSLog
import MultumCore
import MultumProviders

@MainActor
extension AppState {
    @discardableResult
    public func sendMessage(
        text: String,
        explicitReplyTo: Message? = nil,
        explicitSubject: String? = nil,
        targetConversation: Conversation? = nil
    ) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let conv = targetConversation ?? selectedConversation,
              let acc = account(for: conv.accountID),
              let store else { return false }

        let targetReply = explicitReplyTo ?? (targetConversation == nil ? replyTarget : nil)
        let replyPreviewText = Self.replyPreviewText(for: targetReply)
        let tempRemoteID = "local-\(UUID().uuidString)"
        let optimistic = Message(
            conversationID: conv.id,
            accountID: acc.id,
            providerID: conv.providerID,
            remoteID: tempRemoteID,
            senderID: acc.accountIdentifier,
            senderName: "You",
            senderAddress: conv.senderAddress,
            body: trimmed,
            subject: explicitSubject,
            timestamp: Date(),
            isOutgoing: true,
            deliveryStatus: acc.isDemo ? .sent : .sending,
            replyToMessageID: targetReply?.remoteID,
            replyToSenderName: targetReply?.senderName,
            replyToPreview: replyPreviewText
        )

        if targetConversation == nil || conv.id == selectedConversationID {
            replyTarget = nil
        }
        if let selected = selectedConversation,
           joinedConversations(for: selected).contains(where: { $0.id == conv.id }) {
            isSelectedChatNearBottom = true
            messages.append(optimistic)
        }
        var updatedConv = conv
        updatedConv.lastMessageAt = optimistic.timestamp
        updatedConv.lastMessagePreview = Self.formatGroupPreview(trimmed, senderName: "You", isOutgoing: true, isGroup: updatedConv.isGroup)
        stageOutgoingMessage(optimistic, conversation: updatedConv, store: store)

        guard !acc.isDemo else {
            try? await outgoingPersistenceTasks[optimistic.id]?.value
            outgoingPersistenceTasks.removeValue(forKey: optimistic.id)
            pendingOutgoingMessages.removeValue(forKey: optimistic.id)
            scheduleDebouncedReload()
            return true
        }
        return await performTextSend(optimistic, in: updatedConv, account: acc, replyTo: targetReply)
    }

    public func sendAttachments(
        fileURLs: [URL],
        caption: String = "",
        explicitReplyTo: Message? = nil,
        explicitSubject: String? = nil,
        targetConversation: Conversation? = nil
    ) async {
        guard !fileURLs.isEmpty,
              let conv = targetConversation ?? selectedConversation,
              let acc = account(for: conv.accountID)
        else {
            return
        }

        let desc = registry.descriptor(for: acc.providerID)
        let limits = desc?.attachmentLimits ?? .default
        let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "heic", "heif", "gif", "tiff", "bmp"]

        struct ValidFile {
            let url: URL
            let byteSize: Int64
        }

        var validFiles: [ValidFile] = []
        var oversizedNames: [String] = []

        for url in fileURLs {
            let didAccess = url.startAccessingSecurityScopedResource()
            defer {
                if didAccess { url.stopAccessingSecurityScopedResource() }
            }
            let ext = url.pathExtension.lowercased()
            let utType = UTType(filenameExtension: ext)
            let isImage = (utType?.conforms(to: .image) == true) || imageExtensions.contains(ext)
            let maxBytes = limits.limitBytes(isImage: isImage)
            let byteSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0

            if byteSize > maxBytes {
                oversizedNames.append(url.lastPathComponent)
            } else {
                validFiles.append(ValidFile(url: url, byteSize: byteSize))
            }
        }

        if !oversizedNames.isEmpty {
            let formattedMax = ByteCountFormatter.string(fromByteCount: limits.maxFileSizeBytes, countStyle: .file)
            let formattedImgMax = ByteCountFormatter.string(fromByteCount: limits.maxImageSizeBytes, countStyle: .file)
            lastSyncBanner = "Skipped oversized file(s) for \(desc?.displayName ?? "provider") (max img \(formattedImgMax), file \(formattedMax)): \(oversizedNames.joined(separator: ", "))"
        }

        guard !validFiles.isEmpty else { return }

        let batches = limits.partitionIntoBatches(validFiles, byteSize: { $0.byteSize })
        for (batchIndex, batch) in batches.enumerated() {
            for (itemIndex, item) in batch.enumerated() {
                let isFirstOverall = (batchIndex == 0 && itemIndex == 0)
                await sendAttachment(
                    fileURL: item.url,
                    caption: isFirstOverall ? caption : "",
                    explicitReplyTo: isFirstOverall ? explicitReplyTo : nil,
                    explicitSubject: isFirstOverall ? explicitSubject : nil,
                    targetConversation: targetConversation
                )
            }
            if batches.count > 1 && batchIndex < batches.count - 1 {
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    @discardableResult
    public func sendAttachment(
        fileURL: URL,
        caption: String = "",
        explicitReplyTo: Message? = nil,
        explicitSubject: String? = nil,
        targetConversation: Conversation? = nil
    ) async -> Bool {
        guard let conv = targetConversation ?? selectedConversation,
              let acc = account(for: conv.accountID),
              let store else { return false }

        let didAccess = fileURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { fileURL.stopAccessingSecurityScopedResource() }
        }

        let filename = fileURL.lastPathComponent.isEmpty ? "Attachment" : fileURL.lastPathComponent
        let ext = fileURL.pathExtension
        let mimeType = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        let trimmedCaption = caption.trimmingCharacters(in: .whitespacesAndNewlines)

        let stagedURL: URL
        do {
            let supportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            let outgoingDir = supportDir
                .appendingPathComponent("MultumChat", isDirectory: true)
                .appendingPathComponent("outgoing_media", isDirectory: true)
            try FileManager.default.createDirectory(at: outgoingDir, withIntermediateDirectories: true)
            let destURL = outgoingDir.appendingPathComponent("\(UUID().uuidString)-\(filename)")
            try FileManager.default.copyItem(at: fileURL, to: destURL)
            stagedURL = destURL
        } catch {
            lastSyncBanner = String(format: L("%@: Attachment error: %@"), providerDisplayName(for: conv.providerID), error.localizedDescription)
            return false
        }

        let byteSize = (try? stagedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
        let localAttachment = MessageAttachment(
            filename: filename,
            mimeType: mimeType,
            byteSize: byteSize,
            localPath: stagedURL.path
        )

        let targetReply = explicitReplyTo ?? (targetConversation == nil ? replyTarget : nil)
        let replyPreviewText = Self.replyPreviewText(for: targetReply)
        let optimistic = Message(
            conversationID: conv.id,
            accountID: acc.id,
            providerID: conv.providerID,
            remoteID: "local-\(UUID().uuidString)",
            senderID: acc.accountIdentifier,
            senderName: "You",
            senderAddress: conv.senderAddress,
            body: trimmedCaption,
            subject: explicitSubject,
            timestamp: Date(),
            isOutgoing: true,
            deliveryStatus: acc.isDemo ? .sent : .sending,
            replyToMessageID: targetReply?.remoteID,
            replyToSenderName: targetReply?.senderName,
            replyToPreview: replyPreviewText,
            attachments: [localAttachment]
        )

        if targetConversation == nil || conv.id == selectedConversationID {
            replyTarget = nil
        }
        if let selected = selectedConversation,
           joinedConversations(for: selected).contains(where: { $0.id == conv.id }) {
            isSelectedChatNearBottom = true
            messages.append(optimistic)
        }
        var updatedConv = conv
        updatedConv.lastMessageAt = optimistic.timestamp
        let rawAttachPreview = trimmedCaption.isEmpty ? "📎 \(filename)" : trimmedCaption
        updatedConv.lastMessagePreview = Self.formatGroupPreview(rawAttachPreview, senderName: "You", isOutgoing: true, isGroup: updatedConv.isGroup)
        stageOutgoingMessage(optimistic, conversation: updatedConv, store: store)

        guard !acc.isDemo else {
            try? await outgoingPersistenceTasks[optimistic.id]?.value
            outgoingPersistenceTasks.removeValue(forKey: optimistic.id)
            pendingOutgoingMessages.removeValue(forKey: optimistic.id)
            scheduleDebouncedReload()
            return true
        }
        return await performAttachmentSend(
            optimistic,
            attachment: localAttachment,
            fileURL: stagedURL,
            in: updatedConv,
            account: acc,
            replyTo: targetReply
        )
    }

    /// Ensures a recipient conversation exists in memory and SQLite (e.g. a newly entered email address).
    public func ensureForwardRecipientConversation(_ conversation: Conversation) async -> Conversation {
        if let existing = conversations.first(where: {
            $0.accountID == conversation.accountID && $0.remoteID == conversation.remoteID
        }) {
            return existing
        }
        if let store {
            try? await store.upsertConversation(conversation)
        }
        conversations.append(conversation)
        return conversation
    }

    @discardableResult
    public func forward(
        messageIDs: [UUID],
        attachmentRefs: [ForwardAttachmentRef],
        to recipients: [Conversation],
        prefetchedMessages: [Message] = []
    ) async -> Set<UUID> {
        guard !recipients.isEmpty else { return [] }
        var deliveredRecipientIDs: Set<UUID> = []
        var failedRecipientIDs: Set<UUID> = []

        var messageByID: [UUID: Message] = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
        for msg in prefetchedMessages where messageByID[msg.id] == nil {
            messageByID[msg.id] = msg
        }
        let neededIDs = Set(messageIDs).union(attachmentRefs.map(\.messageID))
        let missingIDs = neededIDs.filter { messageByID[$0] == nil }
        if !missingIDs.isEmpty, let selID = selectedConversationID, let dbMsgs = try? await store?.fetchMessages(conversationID: selID) {
            for msg in dbMsgs where messageByID[msg.id] == nil {
                messageByID[msg.id] = msg
            }
        }

        let uniqueMessageIDs = Set(messageIDs)
        let orderedMessages = Array(uniqueMessageIDs)
            .compactMap { messageByID[$0] }
            .sorted { $0.timestamp < $1.timestamp }
        if orderedMessages.count < uniqueMessageIDs.count {
            for recipient in recipients { failedRecipientIDs.insert(recipient.id) }
        }

        let selectedMessageIDSet = Set(orderedMessages.map(\.id))
        let standaloneRefs = attachmentRefs.filter { !selectedMessageIDSet.contains($0.messageID) }
        var resolvedURLCache: [UUID: URL] = [:]

        // Try native server-side forward first for recipients on the same account (no file re-upload).
        var nativeHandledRecipients: Set<UUID> = []
        if !orderedMessages.isEmpty {
            let sourceAccountID = orderedMessages[0].accountID
            if orderedMessages.allSatisfy({ $0.accountID == sourceAccountID }),
               let sourceConv = conversations.first(where: { $0.id == orderedMessages[0].conversationID }),
               let account = accounts.first(where: { $0.id == sourceAccountID }),
               let provider = registry.provider(for: account.providerID) {
                let creds = keychain.load(for: account.id) ?? AccountCredentials()
                for recipient in recipients where recipient.accountID == sourceAccountID {
                    if (try? await provider.forwardMessages(
                        account: account,
                        from: sourceConv,
                        to: recipient,
                        messages: orderedMessages,
                        credentials: creds
                    )) == true {
                        nativeHandledRecipients.insert(recipient.id)
                        deliveredRecipientIDs.insert(recipient.id)
                    }
                }
            }
        }
        let fallbackRecipients = recipients.filter { !nativeHandledRecipients.contains($0.id) }

        for msg in orderedMessages {
            if fallbackRecipients.isEmpty { break }
            let rawBody = Self.forwardableBodyText(for: msg)
            let sourceTitle = conversations.first(where: { $0.id == msg.conversationID })?.title
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cleanBody: String
            if !sourceTitle.isEmpty {
                cleanBody = rawBody.isEmpty ? sourceTitle : "\(sourceTitle):\n\(rawBody)"
            } else {
                cleanBody = rawBody
            }
            if msg.attachments.isEmpty {
                var inlineURLs: [URL] = []
                if msg.providerID == .email && fallbackRecipients.contains(where: { $0.providerID != .email }) {
                    let emailBody = (msg.translatedBody?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                        ? msg.translatedBody! : msg.body
                    inlineURLs = await Self.downloadEmailInlineImages(from: emailBody)
                }
                if inlineURLs.isEmpty {
                    guard !cleanBody.isEmpty else { continue }
                    for recipient in fallbackRecipients {
                        if await sendMessage(text: cleanBody, targetConversation: recipient) {
                            deliveredRecipientIDs.insert(recipient.id)
                        } else {
                            failedRecipientIDs.insert(recipient.id)
                        }
                    }
                } else {
                    for recipient in fallbackRecipients {
                        var allSent = true
                        for (idx, fileURL) in inlineURLs.enumerated() {
                            let ok = await sendAttachment(
                                fileURL: fileURL,
                                caption: idx == 0 ? cleanBody : "",
                                targetConversation: recipient
                            )
                            if !ok { allSent = false }
                        }
                        if allSent {
                            deliveredRecipientIDs.insert(recipient.id)
                        } else {
                            failedRecipientIDs.insert(recipient.id)
                        }
                    }
                }
            } else {
                var resolvedURLs: [URL] = []
                var missingAttachments = false
                for att in msg.attachments {
                    if let cached = resolvedURLCache[att.id] {
                        resolvedURLs.append(cached)
                    } else if let url = await resolveLocalFileURL(for: att, in: msg) {
                        resolvedURLCache[att.id] = url
                        resolvedURLs.append(url)
                    } else {
                        missingAttachments = true
                    }
                }
                if msg.providerID == .email && fallbackRecipients.contains(where: { $0.providerID != .email }) {
                    let emailBody = (msg.translatedBody?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                        ? msg.translatedBody! : msg.body
                    let inlineURLs = await Self.downloadEmailInlineImages(from: emailBody)
                    resolvedURLs.append(contentsOf: inlineURLs)
                }
                if resolvedURLs.isEmpty {
                    if !cleanBody.isEmpty {
                        for recipient in fallbackRecipients {
                            if await sendMessage(text: cleanBody, targetConversation: recipient), !missingAttachments {
                                deliveredRecipientIDs.insert(recipient.id)
                            } else {
                                failedRecipientIDs.insert(recipient.id)
                            }
                        }
                    } else if missingAttachments {
                        for recipient in fallbackRecipients {
                            failedRecipientIDs.insert(recipient.id)
                        }
                    }
                } else {
                    for recipient in fallbackRecipients {
                        var allSent = !missingAttachments
                        for (idx, fileURL) in resolvedURLs.enumerated() {
                            let ok = await sendAttachment(
                                fileURL: fileURL,
                                caption: idx == 0 ? cleanBody : "",
                                targetConversation: recipient
                            )
                            if !ok { allSent = false }
                        }
                        if allSent {
                            deliveredRecipientIDs.insert(recipient.id)
                        } else {
                            failedRecipientIDs.insert(recipient.id)
                        }
                    }
                }
            }
        }

        // Attachment drags still represent the source message's media and caption.
        // Include the caption once when several attachments from that message are selected.
        var captionedMessageIDs = selectedMessageIDSet
        for ref in standaloneRefs {
            guard let parentMsg = messageByID[ref.messageID],
                  let att = parentMsg.attachments.first(where: { $0.id == ref.attachmentID }) else {
                for recipient in recipients { failedRecipientIDs.insert(recipient.id) }
                continue
            }
            let fileURL: URL?
            if let cached = resolvedURLCache[att.id] {
                fileURL = cached
            } else if let resolved = await resolveLocalFileURL(for: att, in: parentMsg) {
                resolvedURLCache[att.id] = resolved
                fileURL = resolved
            } else {
                fileURL = nil
            }
            guard let fileURL else {
                for recipient in recipients { failedRecipientIDs.insert(recipient.id) }
                continue
            }
            let caption = captionedMessageIDs.insert(parentMsg.id).inserted
                ? Self.forwardableBodyText(for: parentMsg) : ""
            for recipient in recipients {
                if await sendAttachment(fileURL: fileURL, caption: caption, targetConversation: recipient) {
                    deliveredRecipientIDs.insert(recipient.id)
                } else {
                    failedRecipientIDs.insert(recipient.id)
                }
            }
        }
        return deliveredRecipientIDs.subtracting(failedRecipientIDs)
    }

    public func stageForwardDraft(
        messageIDs: [UUID],
        attachmentRefs: [ForwardAttachmentRef],
        into targetConversation: Conversation,
        sendImmediately: Bool = false
    ) async {
        var messageByID: [UUID: Message] = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
        let neededIDs = Set(messageIDs).union(attachmentRefs.map(\.messageID))
        let missingIDs = neededIDs.filter { messageByID[$0] == nil }
        if !missingIDs.isEmpty, let selID = selectedConversationID, let dbMsgs = try? await store?.fetchMessages(conversationID: selID) {
            for msg in dbMsgs where messageByID[msg.id] == nil {
                messageByID[msg.id] = msg
            }
        }

        let orderedMessages = Array(Set(messageIDs))
            .compactMap { messageByID[$0] }
            .sorted { $0.timestamp < $1.timestamp }

        let selectedMessageIDSet = Set(orderedMessages.map(\.id))
        let standaloneRefs = attachmentRefs.filter { !selectedMessageIDSet.contains($0.messageID) }

        var textParts: [String] = []
        var resolvedURLs: [URL] = []

        for msg in orderedMessages {
            let rawBody = Self.forwardableBodyText(for: msg)
            let formattedBody: String
            if msg.isOutgoing {
                formattedBody = rawBody
            } else if msg.providerID == .email && targetConversation.providerID == .email {
                let fromName = msg.senderName.trimmingCharacters(in: .whitespacesAndNewlines)
                let fromAddr = msg.senderAddress?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let fromLine: String
                if !fromName.isEmpty && !fromAddr.isEmpty && fromName.lowercased() != fromAddr.lowercased() {
                    fromLine = "\(fromName) <\(fromAddr)>"
                } else {
                    fromLine = fromName.isEmpty ? fromAddr : fromName
                }
                var header = "---------- Forwarded message ----------"
                if !fromLine.isEmpty { header += "\nFrom: \(fromLine)" }
                if let subj = msg.subject?.trimmingCharacters(in: .whitespacesAndNewlines), !subj.isEmpty {
                    header += "\nSubject: \(subj)"
                }
                formattedBody = rawBody.isEmpty ? header : "\(header)\n\n\(rawBody)"
            } else {
                let sourceTitle = (conversations.first(where: { $0.id == msg.conversationID })?.title ?? msg.senderName)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !sourceTitle.isEmpty {
                    formattedBody = rawBody.isEmpty ? sourceTitle : "\(sourceTitle):\n\(rawBody)"
                } else {
                    formattedBody = rawBody
                }
            }
            if !formattedBody.isEmpty {
                textParts.append(formattedBody)
            }
            for att in msg.attachments {
                if let url = await resolveLocalFileURL(for: att, in: msg) {
                    resolvedURLs.append(url)
                }
            }
            if msg.providerID == .email && targetConversation.providerID != .email {
                let emailBody = (msg.translatedBody?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                    ? msg.translatedBody! : msg.body
                let inlineURLs = await Self.downloadEmailInlineImages(from: emailBody)
                resolvedURLs.append(contentsOf: inlineURLs)
            }
        }

        var captionedMessageIDs = selectedMessageIDSet
        for ref in standaloneRefs {
            guard let parentMsg = messageByID[ref.messageID],
                  let att = parentMsg.attachments.first(where: { $0.id == ref.attachmentID }),
                  let url = await resolveLocalFileURL(for: att, in: parentMsg) else {
                continue
            }
            resolvedURLs.append(url)
            if captionedMessageIDs.insert(parentMsg.id).inserted {
                let caption = Self.forwardableBodyText(for: parentMsg)
                if !caption.isEmpty { textParts.append(caption) }
            }
        }

        let combinedText = textParts.joined(separator: "\n\n")
        guard !combinedText.isEmpty || !resolvedURLs.isEmpty else { return }

        if sendImmediately {
            if !resolvedURLs.isEmpty {
                await sendAttachments(
                    fileURLs: resolvedURLs,
                    caption: combinedText,
                    explicitReplyTo: nil,
                    explicitSubject: nil,
                    targetConversation: targetConversation
                )
            } else {
                await sendMessage(
                    text: combinedText,
                    explicitReplyTo: nil,
                    explicitSubject: nil,
                    targetConversation: targetConversation
                )
            }
            return
        }

        pendingStagedDraft = StagedForwardDraft(
            conversationID: targetConversation.id,
            text: combinedText,
            fileURLs: resolvedURLs
        )
        await selectConversation(targetConversation.id)
    }

    private func resolveLocalFileURL(for attachment: MessageAttachment, in message: Message) async -> URL? {
        if let path = attachment.localPath,
           !path.isEmpty,
           FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if let downloaded = await downloadAttachment(message: message, attachment: attachment),
           FileManager.default.fileExists(atPath: downloaded) {
            return URL(fileURLWithPath: downloaded)
        }
        return nil
    }

    private static func forwardableBodyText(for message: Message) -> String {
        let effectiveBody = (message.translatedBody?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? message.translatedBody!
            : message.body
        let effectiveSubject: String? = {
            if let lang = message.translatedLanguage,
               let translatedSubj = UserDefaults.standard.string(forKey: "multum.translation.subject.\(message.id.uuidString).\(lang)"),
               !translatedSubj.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return translatedSubj.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return message.subject?.trimmingCharacters(in: .whitespacesAndNewlines)
        }()
        let trimmed = effectiveBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if message.providerID == .email,
               let subject = effectiveSubject,
               !subject.isEmpty {
                return subject
            }
            return ""
        }
        if message.providerID == .email {
            let cleaned = ChatRowPreviewContent.stripHTMLPreview(trimmed)
            if let subject = effectiveSubject,
               !subject.isEmpty {
                return cleaned.isEmpty ? subject : "\(subject)\n\n\(cleaned)"
            }
            return cleaned
        }
        if !message.attachments.isEmpty {
            let lower = trimmed.lowercased()
            let placeholders: Set<String> = [
                "[voice message]", "[audio]", "voice message", "audio message",
                "🎤 voice message", "🎵 audio", "voice_message.ogg", "voice message.ogg",
                "[sticker]", "sticker", "animatedsticker.tgs", "📎 animatedsticker.tgs"
            ]
            if placeholders.contains(lower) {
                return ""
            }
        }
        return trimmed
    }

    /// Extracts unique, non-tracking remote image URLs from an HTML email body.
    static func extractRemoteImageURLs(from html: String) -> [URL] {
        guard html.lowercased().contains("<img"),
              let imgRegex = try? NSRegularExpression(pattern: "<img\\b[^>]*>", options: [.caseInsensitive]),
              let srcRegex = try? NSRegularExpression(pattern: "\\bsrc\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))", options: [.caseInsensitive]),
              let dimRegex = try? NSRegularExpression(pattern: "\\b(width|height)\\s*=\\s*[\"']?(\\d+)[\"']?", options: [.caseInsensitive]) else {
            return []
        }

        let nsHTML = html as NSString
        let matches = imgRegex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length))
        var seen = Set<String>()
        var result: [URL] = []

        for match in matches {
            let tag = nsHTML.substring(with: match.range)
            let nsTag = tag as NSString

            // Skip explicit 1x1 / 2x2 tracking pixels.
            let dimMatches = dimRegex.matches(in: tag, range: NSRange(location: 0, length: nsTag.length))
            var isTinyPixel = false
            for dm in dimMatches where dm.numberOfRanges >= 3 {
                if let value = Int(nsTag.substring(with: dm.range(at: 2))), value <= 2 {
                    isTinyPixel = true
                    break
                }
            }
            if isTinyPixel { continue }

            guard let srcMatch = srcRegex.firstMatch(in: tag, range: NSRange(location: 0, length: nsTag.length)) else {
                continue
            }
            var rawURL: String?
            for group in 1..<srcMatch.numberOfRanges {
                let r = srcMatch.range(at: group)
                if r.location != NSNotFound {
                    rawURL = nsTag.substring(with: r)
                    break
                }
            }
            guard var urlString = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines), !urlString.isEmpty else {
                continue
            }
            urlString = urlString.replacingOccurrences(of: "&amp;", with: "&")
            let lower = urlString.lowercased()
            guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else { continue }
            if lower.contains("pixel") || lower.contains("spacer") || lower.contains("1x1")
                || lower.contains("/open?") || lower.contains("/open.gif") || lower.contains("track.") {
                continue
            }
            guard let url = URL(string: urlString), seen.insert(urlString).inserted else { continue }
            result.append(url)
        }
        return result
    }

    /// Downloads remote images referenced in an HTML email body to temporary local files.
    static func downloadEmailInlineImages(from html: String, maxCount: Int = 8) async -> [URL] {
        let candidates = extractRemoteImageURLs(from: html)
        guard !candidates.isEmpty else { return [] }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("multum-email-images", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        var downloaded: [URL] = []
        for url in candidates {
            if downloaded.count >= maxCount { break }
            do {
                let (data, response) = try await session.data(from: url)
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode),
                      data.count >= 1024 else {
                    continue
                }
                let mime = (http.mimeType ?? "").lowercased()
                let ext: String
                switch mime {
                case "image/jpeg", "image/jpg": ext = "jpg"
                case "image/png": ext = "png"
                case "image/gif": ext = "gif"
                case "image/webp": ext = "webp"
                default:
                    let pathExt = url.pathExtension.lowercased()
                    if ["jpg", "jpeg", "png", "gif", "webp"].contains(pathExt) {
                        ext = pathExt == "jpeg" ? "jpg" : pathExt
                    } else if mime.hasPrefix("image/") {
                        ext = "jpg"
                    } else {
                        continue
                    }
                }
                let fileURL = tempDir.appendingPathComponent("\(UUID().uuidString).\(ext)")
                try data.write(to: fileURL, options: .atomic)
                downloaded.append(fileURL)
            } catch {
                continue
            }
        }
        return downloaded
    }

    public func retryMessage(_ message: Message) async {
        guard message.isOutgoing,
              let store,
              let conv = conversations.first(where: { $0.id == message.conversationID }),
              let acc = account(for: message.accountID) else { return }

        let retrying = message.updatingDeliveryStatus(.sending)
        if let idx = messages.firstIndex(where: { $0.id == retrying.id }) {
            messages[idx] = retrying
        }
        try? await store.upsertMessages([retrying])
        await reloadAll()

        guard !acc.isDemo else {
            await finalizeOutgoingMessage(retrying.updatingDeliveryStatus(.sent), oldRemoteID: retrying.remoteID, in: conv)
            return
        }

        let replyTo = retrying.replyToMessageID.flatMap { rid in
            messages.first(where: { $0.remoteID == rid })
        }
        if let att = retrying.attachments.first {
            guard let localPath = att.localPath,
                  !localPath.isEmpty,
                  FileManager.default.fileExists(atPath: localPath) else {
                await markOutgoingFailed(retrying, errorText: "Attachment file is no longer available on disk.")
                return
            }
            await performAttachmentSend(
                retrying,
                attachment: att,
                fileURL: URL(fileURLWithPath: localPath),
                in: conv,
                account: acc,
                replyTo: replyTo
            )
        } else {
            await performTextSend(retrying, in: conv, account: acc, replyTo: replyTo)
        }
    }

    @discardableResult
    private func performTextSend(
        _ message: Message,
        in conv: Conversation,
        account acc: Account,
        replyTo: Message?
    ) async -> Bool {
        guard let desc = registry.descriptor(for: acc.providerID) else {
            await markOutgoingFailed(message, errorText: "Provider unavailable.")
            return false
        }
        do {
            if desc.authStrategy == .qrOrPhone {
                let started = ContinuousClock.now
                let nativeRemoteID = try await nativeProtocols.sendMessage(
                    account: acc,
                    conversation: conv,
                    body: message.body,
                    replyTo: replyTo
                )
                outgoingLogger.notice("\(acc.providerID.rawValue, privacy: .public) server acknowledgement \(started.duration(to: .now).description, privacy: .public)")
                let confirmedRemote = (nativeRemoteID?.isEmpty == false) ? nativeRemoteID! : message.remoteID
                let confirmed = Self.replacingRemoteID(message, remoteID: confirmedRemote, status: .sent)
                await finalizeOutgoingMessage(confirmed, oldRemoteID: message.remoteID, in: conv)
                return true
            } else if shouldUseWebBridge(for: acc, descriptor: desc) {
                let ok = await withCheckedContinuation { continuation in
                    webBridge.sendMessage(account: acc, conversation: conv, body: message.body, descriptor: desc) { success in
                        continuation.resume(returning: success)
                    }
                }
                if ok {
                    await finalizeOutgoingMessage(message.updatingDeliveryStatus(.sent), oldRemoteID: message.remoteID, in: conv)
                    return true
                } else {
                    await markOutgoingFailed(message, errorText: "Send failed for \(desc.displayName).")
                    return false
                }
            } else if let provider = registry.provider(for: acc.providerID) {
                let credentials = keychain.load(for: acc.id)
                let draft = try await provider.sendMessage(
                    account: acc,
                    conversation: conv,
                    body: message.body,
                    replyTo: replyTo,
                    subject: message.subject,
                    credentials: credentials
                )
                let confirmed = Self.replacingRemoteID(message, remoteID: draft.remoteID, status: .sent, emailMessageID: draft.emailMessageID)
                await finalizeOutgoingMessage(confirmed, oldRemoteID: message.remoteID, in: conv)
                return true
            } else {
                await finalizeOutgoingMessage(message.updatingDeliveryStatus(.sent), oldRemoteID: message.remoteID, in: conv)
                return true
            }
        } catch {
            await markOutgoingFailed(message, errorText: "Send failed: \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    private func performAttachmentSend(
        _ message: Message,
        attachment: MessageAttachment,
        fileURL: URL,
        in conv: Conversation,
        account acc: Account,
        replyTo: Message?
    ) async -> Bool {
        guard let desc = registry.descriptor(for: acc.providerID) else {
            await markOutgoingFailed(message, errorText: "Provider unavailable.")
            return false
        }
        do {
            if desc.authStrategy == .qrOrPhone {
                let nativeRemoteID = try await nativeProtocols.sendAttachment(
                    account: acc,
                    conversation: conv,
                    fileURL: fileURL,
                    filename: attachment.filename,
                    mimeType: attachment.mimeType,
                    caption: message.body,
                    replyTo: replyTo
                )
                let confirmedRemote = (nativeRemoteID?.isEmpty == false) ? nativeRemoteID! : message.remoteID
                let confirmed = Self.replacingRemoteID(message, remoteID: confirmedRemote, status: .sent)
                await finalizeOutgoingMessage(confirmed, oldRemoteID: message.remoteID, in: conv)
                return true
            } else if shouldUseWebBridge(for: acc, descriptor: desc) {
                let ok = await withCheckedContinuation { continuation in
                    webBridge.sendAttachment(
                        account: acc,
                        conversation: conv,
                        descriptor: desc,
                        fileURL: fileURL,
                        caption: message.body
                    ) { success in
                        continuation.resume(returning: success)
                    }
                }
                if ok {
                    await finalizeOutgoingMessage(message.updatingDeliveryStatus(.sent), oldRemoteID: message.remoteID, in: conv)
                    return true
                } else {
                    await markOutgoingFailed(message, errorText: "Attachment send failed for \(desc.displayName).")
                    return false
                }
            } else if let provider = registry.provider(for: acc.providerID) {
                let credentials = keychain.load(for: acc.id)
                let draft = try await provider.sendAttachment(
                    account: acc,
                    conversation: conv,
                    fileURL: fileURL,
                    caption: message.body,
                    replyTo: replyTo,
                    subject: message.subject,
                    credentials: credentials
                )
                let mergedAtts = draft.attachments.isEmpty ? message.attachments : draft.attachments
                let confirmed = Self.replacingRemoteID(
                    message.updatingAttachments(mergedAtts),
                    remoteID: draft.remoteID,
                    status: .sent,
                    emailMessageID: draft.emailMessageID
                )
                await finalizeOutgoingMessage(confirmed, oldRemoteID: message.remoteID, in: conv)
                return true
            } else {
                await finalizeOutgoingMessage(message.updatingDeliveryStatus(.sent), oldRemoteID: message.remoteID, in: conv)
                return true
            }
        } catch {
            await markOutgoingFailed(message, errorText: "Attachment failed: \(error.localizedDescription)")
            return false
        }
    }

    private func stageOutgoingMessage(_ message: Message, conversation: Conversation, store: SQLiteStore) {
        pendingOutgoingMessages[message.id] = message
        pendingOutgoingPreviews[conversation.id] = conversation
        rebuildSidebarConversations()
        let started = ContinuousClock.now
        outgoingPersistenceTasks[message.id] = Task { @MainActor [weak self] in
            try await store.upsertMessages([message])
            try await store.upsertConversation(conversation)
            outgoingLogger.notice("\(message.providerID.rawValue, privacy: .public) initial persistence \(started.duration(to: .now).description, privacy: .public)")
            if let self {
                self.persistedOutgoingPreviewDates[conversation.id] = max(self.persistedOutgoingPreviewDates[conversation.id] ?? .distantPast, conversation.lastMessageAt)
                self.scheduleDebouncedReload()
            }
        }
    }

    private func schedulePostSendSync(conversation: Conversation) {
        guard let account = account(for: conversation.accountID), !account.isDemo,
              let descriptor = registry.descriptor(for: account.providerID),
              let selected = selectedConversation,
              joinedConversations(for: selected).contains(where: { $0.id == conversation.id }) else { return }
        if descriptor.authStrategy == .qrOrPhone {
            nativeProtocols.syncMessages(account: account, conversation: conversation)
            return
        }
        guard !shouldUseWebBridge(for: account, descriptor: descriptor),
              let provider = registry.provider(for: account.providerID), let store else { return }
        let credentials = keychain.load(for: account.id)
        let operation = UUID()
        postSendSyncTasks[conversation.id]?.cancel()
        postSendSyncOperations[conversation.id] = operation
        postSendSyncTasks[conversation.id] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.postSendSyncOperations[conversation.id] == operation {
                    self.postSendSyncOperations.removeValue(forKey: conversation.id)
                    self.postSendSyncTasks.removeValue(forKey: conversation.id)
                }
            }
            do {
                let fetched = try await provider.syncMessages(account: account, conversation: conversation, credentials: credentials)
                try Task.checkCancellation()
                // A bounded history page supplements local history; it never replaces it.
                try await store.upsertMessages(fetched)
                self.scheduleAutoForwardIfNeeded(for: fetched)
                guard !Task.isCancelled, let visible = self.selectedConversation,
                      self.joinedConversations(for: visible).contains(where: { $0.id == conversation.id }) else { return }
                await self.refreshSelectedMessages(conversationID: visible.id)
                await self.markVisibleConversationRead()
            } catch is CancellationError {
                // A later successful send requested a newer snapshot.
            } catch {
                guard !Task.isCancelled else { return }
                // Sending was already acknowledged. A refresh error must not
                // revert its delivery status or cause an automatic resend.
                self.lastSyncBanner = String(format: L("%@ messages error: %@"), descriptor.displayName, error.localizedDescription)
            }
        }
    }

    private func finalizeOutgoingMessage(_ updated: Message, oldRemoteID: String, in conv: Conversation) async {
        guard let store else { return }
        // The server acknowledgement is already authoritative, even if the
        // SQLite writer is busy saving a background history batch.
        pendingOutgoingMessages[updated.id] = updated
        if let index = storedMessages.firstIndex(where: { $0.id == updated.id }) { storedMessages[index] = updated }
        let started = ContinuousClock.now
        do {
            try await outgoingPersistenceTasks[updated.id]?.value
            try await store.confirmOutgoingMessage(updated, oldRemoteID: oldRemoteID)
            outgoingPersistenceTasks.removeValue(forKey: updated.id)
            if let index = storedMessages.firstIndex(where: { $0.id == updated.id }) { storedMessages[index] = updated }
            else if let selected = selectedConversation, joinedConversations(for: selected).contains(where: { $0.id == conv.id }) { storedMessages.append(updated) }
            pendingOutgoingMessages.removeValue(forKey: updated.id)
            outgoingLogger.notice("\(updated.providerID.rawValue, privacy: .public) confirmation persistence \(started.duration(to: .now).description, privacy: .public)")
        } catch {
            lastSyncBanner = String(format: L("Could not save sent message: %@"), error.localizedDescription)
            return
        }
        if let index = messages.firstIndex(where: { $0.id == updated.id }) { messages[index] = updated }
        schedulePostSendSync(conversation: conv)
        if let account = account(for: conv.accountID),
           let canonicalizer = registry.provider(for: conv.providerID) as? any DirectConversationCanonicalizing,
           let canonicalID = try? await canonicalizer.canonicalDirectConversationRemoteID(
                account: account, conversation: conv, credentials: keychain.load(for: account.id)
           ), canonicalID != conv.remoteID,
           let destinationID = try? await store.mergeConversationAliases(
                accountID: account.id, canonicalRemoteID: canonicalID, aliases: [conv.remoteID]
           ), selectedConversationID == conv.id, destinationID != conv.id {
            await reloadAll()
            await selectConversation(destinationID)
        }
        if selectedConversationID == conv.id {
            await refreshSelectedMessages(conversationID: conv.id)
        }
        await reloadAll()
    }

    private func markOutgoingFailed(_ message: Message, errorText: String) async {
        guard let store else { return }
        let failed = message.updatingDeliveryStatus(.failed)
        pendingOutgoingMessages[failed.id] = failed
        try? await outgoingPersistenceTasks[message.id]?.value
        outgoingPersistenceTasks.removeValue(forKey: message.id)
        if let idx = self.messages.firstIndex(where: { $0.id == failed.id }) {
            self.messages[idx] = failed
        }
        try? await store.upsertMessages([failed])
        pendingOutgoingMessages.removeValue(forKey: failed.id)
        self.lastSyncBanner = errorText
        await reloadAll()
    }
}
