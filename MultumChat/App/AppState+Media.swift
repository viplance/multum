import Foundation
import OSLog
import MultumCore
import MultumProviders

@MainActor
extension AppState {
    public func downloadAttachment(message: Message, attachment: MessageAttachment) async -> String? {
        if let pending = attachmentDownloadTasks[attachment.id] { return await pending.value }
        // A row can be recreated while downloading. Its cancellation must not
        // cancel the shared transfer or leave subsequent callers with no result.
        let task = Task { @MainActor [weak self] in
            await self?.downloadAndPublishAttachment(message: message, attachment: attachment)
        }
        attachmentDownloadTasks[attachment.id] = task
        let path = await task.value
        attachmentDownloadTasks.removeValue(forKey: attachment.id)
        return path
    }

    func downloadAndPublishAttachment(message: Message, attachment: MessageAttachment) async -> String? {
        // A row/prefetch task may still hold the pre-download message snapshot.
        let currentAttachment = messages.first(where: { $0.id == message.id })?.attachments.first(where: { $0.id == attachment.id }) ?? attachment
        if let existing = currentAttachment.localPath,
           !existing.isEmpty,
           FileManager.default.fileExists(atPath: existing) {
            return existing
        }
        guard let payload = attachment.remotePayload,
              !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            attachmentErrorByID[attachment.id] = "Re-link account in Settings to download older media."
            return nil
        }
        guard let store,
              let acc = account(for: message.accountID) else {
            return nil
        }
        guard !downloadingAttachmentIDs.contains(attachment.id) else {
            return nil
        }
        downloadingAttachmentIDs.insert(attachment.id)
        attachmentErrorByID.removeValue(forKey: attachment.id)
        defer {
            downloadingAttachmentIDs.remove(attachment.id)
        }

        do {
            let localPath: String
            if !acc.isDemo, let downloader = registry.provider(for: acc.providerID) as? any NativeAttachmentDownloading {
                localPath = try await downloader.downloadAttachment(account: acc, attachment: attachment, credentials: keychain.load(for: acc.id))
            } else if !acc.isDemo,
               message.providerID == .teams,
               payload.hasPrefix("https://") {
                let creds = keychain.load(for: acc.id)
                if TeamsChatServiceClient.hasNativeToken(creds) {
                    do {
                        localPath = try await TeamsChatServiceClient.downloadAttachment(
                            remoteURL: payload,
                            filename: attachment.filename,
                            credentials: creds
                        )
                    } catch {
                        let msg = error.localizedDescription
                        let isAuthError = msg.contains("401") || msg.contains("403")
                            || msg.localizedCaseInsensitiveContains("unauthorized")
                            || msg.localizedCaseInsensitiveContains("authentication")
                        guard isAuthError else { throw error }
                        let renewed = try await TeamsSessionRenewal.shared.credentials(
                            account: acc, supplied: creds, force: true, keychain: keychain
                        )
                        localPath = try await TeamsChatServiceClient.downloadAttachment(
                            remoteURL: payload,
                            filename: attachment.filename,
                            credentials: renewed
                        )
                    }
                } else {
                    localPath = try await nativeProtocols.downloadAttachment(
                        account: acc,
                        messageRemoteID: message.remoteID,
                        attachment: attachment
                    )
                }
            } else {
                localPath = try await nativeProtocols.downloadAttachment(
                    account: acc,
                    messageRemoteID: message.remoteID,
                    attachment: attachment
                )
            }
            guard !localPath.isEmpty else {
                attachmentErrorByID[attachment.id] = "Empty media file returned."
                return nil
            }
            // Other attachments may have completed while this download was suspended.
            let storedMessages = try? await store.fetchMessages(conversationID: message.conversationID)
            let currentMessage = messages.first(where: { $0.id == message.id })
                ?? storedMessages?.first(where: { $0.id == message.id })
                ?? message
            let updatedAttachments = currentMessage.attachments.map { item in
                item.matchesRemoteMedia(attachment) ? item.updatingLocalPath(localPath) : item
            }
            // Publish the completed file before waiting for the SQLite writer.
            if let idx = messages.firstIndex(where: { $0.accountID == message.accountID && $0.remoteID == message.remoteID }) {
                let visibleAttachments = messages[idx].attachments.map { item in
                    item.matchesRemoteMedia(attachment) ? item.updatingLocalPath(localPath) : item
                }
                messages[idx] = messages[idx].updatingAttachments(visibleAttachments)
                if let selectedConversationID { cacheMessages(messages, for: selectedConversationID) }
            } else {
                recentMessagesCache.removeValue(forKey: message.conversationID)
            }
            mediaDownloadRevision &+= 1
            try? await store.updateMessageAttachments(messageID: currentMessage.id, attachments: updatedAttachments)
            return localPath
        } catch {
            attachmentErrorByID[attachment.id] = error.localizedDescription
            return nil
        }
    }


    public func downloadReactionImage(accountID: UUID, remoteURL: String) async -> String? {
        if let cached = reactionImagePathCache[remoteURL],
           FileManager.default.fileExists(atPath: cached) {
            return cached
        }
        guard let acc = account(for: accountID), !acc.isDemo,
              acc.providerID == .teams else {
            return nil
        }
        let creds = keychain.load(for: acc.id)
        guard TeamsChatServiceClient.hasNativeToken(creds) else { return nil }
        if let path = try? await TeamsChatServiceClient.downloadAttachment(
            remoteURL: remoteURL,
            filename: "reaction.png",
            credentials: creds
        ), !path.isEmpty {
            reactionImagePathCache[remoteURL] = path
            return path
        }
        return nil
    }

    public func refreshVisibleReactions(conversationID: UUID, visibleMessageIDs: Set<UUID>) async {
        guard selectedConversationID == conversationID,
              let conversation = selectedConversation,
              let account = account(for: conversation.accountID), !account.isDemo else { return }
        await nativeProtocols.refreshReactions(
            account: account, conversation: conversation,
            messages: messages.filter { visibleMessageIDs.contains($0.id) }
        )
    }

    // Reaction toggle moved to AppState+Reactions.swift

    public func setConversationArchived(_ conversation: Conversation, archived: Bool) async {
        await mutateConversation(conversation, field: .archived, value: archived)
    }

    public func setConversationPinned(_ conversation: Conversation, pinned: Bool) async {
        await mutateConversation(conversation, field: .pinned, value: pinned)
    }

    /// Sets or clears the per-chat auto-translate target language and persists it in SQLite.
    public func setAutoTranslateLanguage(_ language: String?, for conversation: Conversation) async {
        guard let store else { return }
        try? await store.setConversationAutoTranslate(conversationID: conversation.id, language: language)
        if let idx = conversations.firstIndex(where: { $0.id == conversation.id }) {
            conversations[idx].autoTranslateLanguage = language
        }
    }


    /// Load media as rows appear, including older messages outside the recent prefetch window.
    public func prefetchVisibleMedia(in message: Message) async {
        guard let selected = selectedConversation,
              joinedConversations(for: selected).contains(where: { $0.id == message.conversationID }) else { return }
        let maxVideoMB = UserDefaults.standard.object(forKey: "multum.videoPrefetchMaxMB") as? Int ?? 50
        let maxVideoBytes = Int64(max(0, maxVideoMB)) * 1_048_576
        for attachment in message.attachments {
            guard !Task.isCancelled, selectedConversationID == selected.id else { return }
            let isImage = AttachmentBubbleCard.isImageFile(attachment)
            let isAnimatedSticker = TGSStickerDecoder.isAnimatedSticker(filename: attachment.filename, mimeType: attachment.mimeType)
                && (attachment.byteSize == 0 || attachment.byteSize <= 2_000_000)
            let isVideo = AttachmentBubbleCard.isVideoFile(attachment)
                && maxVideoBytes > 0 && attachment.byteSize > 0 && attachment.byteSize <= maxVideoBytes
            guard isImage || isAnimatedSticker || isVideo,
                  attachment.remotePayload?.isEmpty == false,
                  attachmentErrorByID[attachment.id] == nil else { continue }
            _ = await downloadAttachment(message: message, attachment: attachment)
        }
    }

    func scheduleMediaPrefetch(for conversationID: UUID) {
        if prefetchConversationID == conversationID, let existing = prefetchTask, !existing.isCancelled {
            return
        }
        prefetchTask?.cancel()
        prefetchConversationID = conversationID
        let recentMessages = Array(messages.suffix(25).reversed())
        var candidates: [(Message, MessageAttachment)] = []
        let maxVideoMB = UserDefaults.standard.object(forKey: "multum.videoPrefetchMaxMB") as? Int ?? 50
        let maxVideoBytes = Int64(max(0, maxVideoMB)) * 1_048_576
        for msg in recentMessages {
            for att in msg.attachments {
                let hasFile = att.localPath.map { !$0.isEmpty && FileManager.default.fileExists(atPath: $0) } ?? false
                let hasPayload = att.remotePayload.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
                guard !hasFile && hasPayload else { continue }
                let isImage = AttachmentBubbleCard.isImageFile(att)
                let isCompactPDF = att.mimeType.localizedCaseInsensitiveContains("pdf") && att.byteSize > 0 && att.byteSize <= 5_000_000
                let isAnimatedSticker = TGSStickerDecoder.isAnimatedSticker(filename: att.filename, mimeType: att.mimeType)
                    && (att.byteSize == 0 || att.byteSize <= 2_000_000)
                let isPrefetchableVideo = maxVideoBytes > 0
                    && AttachmentBubbleCard.isVideoFile(att)
                    && att.byteSize > 0
                    && att.byteSize <= maxVideoBytes
                if isImage || isCompactPDF || isAnimatedSticker || isPrefetchableVideo {
                    candidates.append((msg, att))
                    if candidates.count >= 8 { break }
                }
            }
            if candidates.count >= 8 { break }
        }
        guard !candidates.isEmpty else { return }

        prefetchTask = Task { @MainActor [weak self] in
            defer {
                if self?.prefetchConversationID == conversationID {
                    self?.prefetchTask = nil
                }
            }
            guard let self else { return }
            for (msg, att) in candidates {
            if Task.isCancelled || self.selectedConversationID != conversationID {
                break
            }
            _ = await self.downloadAttachment(message: msg, attachment: att)
        }
    }
}

    func scheduleUnreadConversationsPrefetch() {
        let visibleIDs = Set(filteredConversations.prefix(20).map(\.id))
        let nowUnread = conversations
            .filter { conv in
                conv.unreadCount > 0
                    && !conv.isArchived
                    && conv.id != selectedConversationID
                    && !refreshingAccountIDs.contains(conv.accountID)
                    && unreadPrefetchTimestamps[conv.id] != conv.lastMessageAt
            }
            .sorted { lhs, rhs in
                let lhsVisible = visibleIDs.contains(lhs.id)
                let rhsVisible = visibleIDs.contains(rhs.id)
                if lhsVisible != rhsVisible { return lhsVisible }
                if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
                return lhs.lastMessageAt > rhs.lastMessageAt
            }
            .prefix(20)

        guard !nowUnread.isEmpty else { return }
        let queue = Array(nowUnread)
        let log = Logger(subsystem: "enotix.MultumChat", category: "MediaPrefetch")
        log.info("queue count=\(queue.count) titles=\(queue.prefix(5).map(\.title).joined(separator: ", "), privacy: .public)")
        unreadPrefetchTask?.cancel()
        unreadPrefetchTask = Task(priority: .medium) { @MainActor [weak self] in
            defer { self?.unreadPrefetchTask = nil }
            guard let self else { return }
            let maxVideoMB = UserDefaults.standard.object(forKey: "multum.videoPrefetchMaxMB") as? Int ?? 50
            let maxVideoBytes = Int64(max(0, maxVideoMB)) * 1_048_576
            for conv in queue {
                guard !Task.isCancelled else { break }
                // Priority 1: yield while the open chat is actively downloading media.
                while !self.downloadingAttachmentIDs.isEmpty && !Task.isCancelled {
                    log.info("yielding for downloadingAttachmentIDs count=\(self.downloadingAttachmentIDs.count)")
                    try? await Task.sleep(for: .milliseconds(300))
                }
                guard !Task.isCancelled else { break }
                if self.refreshingAccountIDs.contains(conv.accountID) {
                    log.info("skip refreshing conv=\(conv.title, privacy: .public)")
                    continue
                }
                guard let acc = self.account(for: conv.accountID), !acc.isDemo,
                      let store = self.store else { continue }

                log.info("start conv=\(conv.title, privacy: .public) unread=\(conv.unreadCount) beforeFetch")

                // Prefetch photos & compact videos for the newest unread messages in this chat.
                let recent = (try? await store.fetchMessages(conversationID: conv.id, limit: 15)) ?? []
                let totalAtts = recent.reduce(0) { $0 + $1.attachments.count }
                log.info("fetched conv=\(conv.title, privacy: .public) recent=\(recent.count) totalAtts=\(totalAtts) lastRemote=\(recent.last?.remoteID ?? "nil", privacy: .public)")
                var mediaCount = 0
                for msg in recent.reversed() {
                    guard !Task.isCancelled else { break }
                    for att in msg.attachments {
                        guard mediaCount < 6 else { break }
                        let hasFile = att.localPath.map { !$0.isEmpty && FileManager.default.fileExists(atPath: $0) } ?? false
                        let hasPayload = att.remotePayload.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
                        guard !hasFile && hasPayload else { continue }
                        let isImage = AttachmentBubbleCard.isImageFile(att)
                        let isVideo = maxVideoBytes > 0
                            && AttachmentBubbleCard.isVideoFile(att)
                            && att.byteSize > 0
                            && att.byteSize <= maxVideoBytes
                        log.info("att conv=\(conv.title, privacy: .public) msg=\(msg.remoteID, privacy: .public) file=\(att.filename, privacy: .public) isImage=\(isImage) isVideo=\(isVideo) bytes=\(att.byteSize) maxBytes=\(maxVideoBytes)")
                        if isImage || isVideo {
                            let res = await self.downloadAttachment(message: msg, attachment: att)
                            log.info("att done conv=\(conv.title, privacy: .public) msg=\(msg.remoteID, privacy: .public) ok=\(res != nil)")
                            mediaCount += 1
                        }
                    }
                }
                if !Task.isCancelled {
                    self.unreadPrefetchTimestamps[conv.id] = conv.lastMessageAt
                }

                // Yield between conversations to keep UI scrolling/input responsive.
                try? await Task.sleep(for: .milliseconds(450))
            }
        }
    }

    /// Attachments of the conversation's newest message (or latest photo/video gallery group) for chat list thumbnails.
    func latestMediaOnlyAttachments(conversationID: UUID) async -> [MessageAttachment] {
        guard let store else { return [] }
        let recent = (try? await store.fetchMessages(conversationID: conversationID, limit: 25)) ?? []
        let targetMessages: [Message]
        if let lastGroup = MediaGalleryGrouper.groupMessages(recent).last,
           lastGroup.isGallery {
            targetMessages = lastGroup.messages
        } else {
            targetMessages = recent.last.map { [$0] } ?? []
        }
        let missing = targetMessages.flatMap { msg in
            msg.attachments.compactMap { att -> (Message, MessageAttachment)? in
                let hasLocal = att.localPath.map { !$0.isEmpty && FileManager.default.fileExists(atPath: $0) } ?? false
                let hasPayload = att.remotePayload.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
                return (!hasLocal && hasPayload) ? (msg, att) : nil
            }
        }
        if !missing.isEmpty {
            Task { @MainActor [weak self] in
                guard let self else { return }
                for (msg, att) in missing.prefix(5) {
                    _ = await self.downloadAttachment(message: msg, attachment: att)
                }
            }
        }
        if let lastGroup = MediaGalleryGrouper.groupMessages(recent).last,
           lastGroup.isGallery {
            return lastGroup.messages.flatMap(\.attachments)
        }
        return (try? await store.latestMediaOnlyAttachments(conversationID: conversationID)) ?? []
    }

    public func resetDemoWorkspace() async {
        guard let store else { return }
        try? await store.clearDemoData()
        try? await DemoDataSeeder.seedDemoWorkspace(into: store)
        selectedConversationID = nil
        await reloadAll()
    }

    public func clearDemoData() async {
        guard let store else { return }
        try? await store.clearDemoData()
        selectedConversationID = nil
        await reloadAll()
    }

    // performSearch moved to AppState+Search.swift

    static func formatGroupPreview(
        _ preview: String,
        senderName: String,
        isOutgoing: Bool,
        isGroup: Bool
    ) -> String {
        let trimmedPreview = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPreview.isEmpty else { return "" }
        guard isGroup else { return trimmedPreview }
        let sender = isOutgoing ? "You" : senderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sender.isEmpty else { return trimmedPreview }
        if trimmedPreview.hasPrefix("\(sender):") {
            return trimmedPreview
        }
        return "\(sender): \(trimmedPreview)"
    }

    // MARK: - Cache Management

    private static var attachmentsDirectoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("MultumChat/Attachments", isDirectory: true)
    }

    public struct CacheUsage: Sendable, Equatable {
        public let attachmentsBytes: Int64
        public let sqliteBytes: Int64
    }

    public func computeCacheUsage() async -> CacheUsage {
        let attURL = Self.attachmentsDirectoryURL
        let dbPath = await store?.path
        return await Task.detached(priority: .utility) {
            let fm = FileManager.default
            var attBytes: Int64 = 0
            if let enumerator = fm.enumerator(
                at: attURL,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) {
                while let fileURL = enumerator.nextObject() as? URL {
                    guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                          values.isRegularFile == true,
                          let size = values.fileSize else { continue }
                    attBytes += Int64(size)
                }
            }

            var dbBytes: Int64 = 0
            if let dbPath {
                for candidate in [dbPath, dbPath + "-wal", dbPath + "-shm"] {
                    if let attrs = try? fm.attributesOfItem(atPath: candidate),
                       let size = attrs[.size] as? NSNumber {
                        dbBytes += size.int64Value
                    }
                }
            }
            return CacheUsage(attachmentsBytes: attBytes, sqliteBytes: dbBytes)
        }.value
    }

    public func clearAttachmentsCache() async {
        let attURL = Self.attachmentsDirectoryURL
        let prefix = attURL.path
        await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            if let items = try? fm.contentsOfDirectory(at: attURL, includingPropertiesForKeys: nil) {
                for item in items {
                    try? fm.removeItem(at: item)
                }
            }
            try? fm.createDirectory(at: attURL, withIntermediateDirectories: true)
        }.value

        try? await store?.clearLocalAttachmentPaths(under: prefix)

        // Update in-memory messages so open chats immediately drop stale file paths
        let fm = FileManager.default
        for idx in messages.indices {
            let msg = messages[idx]
            guard !msg.attachments.isEmpty else { continue }
            var changed = false
            let cleaned = msg.attachments.map { att -> MessageAttachment in
                guard let localPath = att.localPath,
                      localPath.hasPrefix(prefix) || !fm.fileExists(atPath: localPath) else {
                    return att
                }
                changed = true
                return MessageAttachment(
                    id: att.id,
                    filename: att.filename,
                    mimeType: att.mimeType,
                    byteSize: att.byteSize,
                    localPath: nil,
                    thumbnailPath: att.thumbnailPath.flatMap { path in
                        if path.hasPrefix(prefix) { return nil }
                        return fm.fileExists(atPath: path) ? path : nil
                    },
                    remotePayload: att.remotePayload,
                    isRoundVideo: att.isRoundVideo
                )
            }
            if changed {
                messages[idx] = msg.updatingAttachments(cleaned)
            }
        }
        mediaDownloadRevision &+= 1
    }


}
