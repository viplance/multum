import Foundation
import OSLog
import MultumCore
import MultumProviders

@MainActor
extension AppState {
    public func connectNativeAccounts() {
        var unlinkedLabels: [String] = []
        for acc in accounts where !acc.isDemo {
            guard let desc = registry.descriptor(for: acc.providerID), desc.authStrategy == .qrOrPhone else { continue }
            if nativeProtocols.hasSavedSession(for: acc.id, providerID: acc.providerID) {
                nativeProtocols.connect(account: acc)
            } else {
                markAccountDisconnected(acc.id)
                unlinkedLabels.append("\(desc.displayName) (\(acc.displayName))")
            }
        }
        if !unlinkedLabels.isEmpty {
            lastSyncBanner = "Open Settings -> QR icon to link native protocol for: \(unlinkedLabels.joined(separator: ", "))."
        }
    }

    public func clearBufferedNativeEvents(for accountID: UUID) {
        bufferedConversationsByAccount.removeValue(forKey: accountID)
        bufferedMessagesByAccount.removeValue(forKey: accountID)
    }

    public func prepareAccountForNativeRelink(accountID: UUID) async {
        guard let store else { return }
        try? await store.clearEmptyConversations(accountID: accountID)
        await reloadAll()
    }

    func flushBufferedNativeEvents(for accountID: UUID, store: SQLiteStore) async {
        let bufferedConvs = bufferedConversationsByAccount.removeValue(forKey: accountID) ?? []
        let bufferedMsgs = bufferedMessagesByAccount.removeValue(forKey: accountID) ?? []
        guard !bufferedConvs.isEmpty || !bufferedMsgs.isEmpty else { return }

        enqueueNativePersistence { [weak self] in
            guard let self else { return }
            for update in bufferedConvs {
                await self.persistNativeConversation(update, store: store)
            }
            for (providerID, payloads) in bufferedMsgs {
                await self.persistNativeMessages(accountID: accountID, providerID: providerID, payloads: payloads, store: store)
            }
            await self.reloadAll()
        }
        await pendingNativePersistence?.value
    }

    func resolvedNativeTitle(for update: NativeConversationUpdate) -> String {
        let title = update.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let descriptor = account(for: update.accountID).flatMap { registry.descriptor(for: $0.providerID) }
        if title.isEmpty || title == "Group" || title == descriptor?.displayName || title == descriptor?.shortName {
            return update.remoteID
        }
        // SQLite keeps an established contact/group name stable across partial updates.
        return title
    }

    func persistNativeConversation(_ update: NativeConversationUpdate, store: SQLiteStore) async {
        if !update.aliasRemoteIDs.isEmpty {
            let selectedAlias = selectedConversation.map {
                $0.accountID == update.accountID && update.aliasRemoteIDs.contains($0.remoteID)
            } ?? false
            do {
                if let canonicalID = try await store.mergeConversationAliases(
                    accountID: update.accountID, canonicalRemoteID: update.remoteID, aliases: update.aliasRemoteIDs
                ), selectedAlias {
                    await reloadAll()
                    await selectConversation(canonicalID)
                }
            } catch {
                lastSyncBanner = "Could not merge contact identities: \(error.localizedDescription)"
                return
            }
        }
        if update.identityOnly {
            scheduleDebouncedReload()
            return
        }
        let acc = self.account(for: update.accountID)
        let providerID = acc?.providerID ?? (update.remoteID.hasPrefix("tg-") ? .telegram : .whatsapp)
        let accLabel = acc?.displayName ?? providerID.rawValue
        let resolvedTitle = resolvedNativeTitle(for: update)
        let effectiveUnread = update.unreadCount
        let conv = Conversation(
            accountID: update.accountID,
            providerID: providerID,
            remoteID: update.remoteID,
            title: resolvedTitle,
            subtitle: update.isGroup ? "Group · \(accLabel)" : accLabel,
            isGroup: update.isGroup,
            participantNames: [resolvedTitle],
            unreadCount: effectiveUnread,
            lastMessageAt: update.lastMessageTimestamp,
            lastMessagePreview: TGSStickerDecoder.humanReadablePreview(update.lastMessagePreview),
            isPinned: update.isPinned ?? false,
            isArchived: update.isArchived ?? false,
            avatarURL: update.avatarURL,
            parentRemoteID: update.parentRemoteID,
            hasSubchats: update.hasSubchats,
            presence: update.presence,
            participantCount: update.participantCount
        )
        try? await store.upsertConversation(conv)
        if update.isArchived != nil {
            let fetched = try? await store.fetchConversations(accountID: update.accountID)
            if let existing = fetched?.first(where: { $0.remoteID == update.remoteID }) {
                try? await store.setConversationUnreadCount(conversationID: existing.id, unreadCount: update.unreadCount)
            }
        }
        if let explicitArchived = update.isArchived {
            try? await store.setConversationArchived(
                accountID: update.accountID,
                remoteID: update.remoteID,
                archived: explicitArchived
            )
        }
        if let explicitPinned = update.isPinned {
            try? await store.setConversationPinned(
                accountID: update.accountID,
                remoteID: update.remoteID,
                pinned: explicitPinned
            )
        }
        self.scheduleDebouncedReload()
    }

    func persistNativeMessages(
        accountID: UUID,
        providerID: ProviderID,
        payloads: [NativeMessagePayload],
        store: SQLiteStore
    ) async {
        let grouped = Dictionary(grouping: payloads, by: \.conversationRemoteID)
        var existingByRemote: [String: Conversation] = [:]
        if let fetchedConvs = try? await store.fetchConversations(accountID: accountID) {
            for c in fetchedConvs {
                existingByRemote[c.remoteID] = c
            }
        }

        var touchedSelected = false
        var selectedHasIncoming = false
        var anyConversationChanged = false
        for (convRemoteID, items) in grouped where !convRemoteID.isEmpty {
            let conv: Conversation
            if let existing = existingByRemote[convRemoteID] {
                conv = existing
            } else {
                anyConversationChanged = true
                let latest = items.max(by: { $0.timestamp < $1.timestamp })
                let isGroup = convRemoteID.contains("@g.us") || convRemoteID.hasPrefix("tg-peer:-")
                let accLabel = self.account(for: accountID)?.displayName ?? providerID.rawValue
                let placeholderTitle = convRemoteID
                let created = Conversation(
                    accountID: accountID,
                    providerID: providerID,
                    remoteID: convRemoteID,
                    title: placeholderTitle,
                    subtitle: isGroup ? "Group · \(accLabel)" : accLabel,
                    isGroup: isGroup,
                    lastMessageAt: latest.map { Date(timeIntervalSince1970: TimeInterval($0.timestamp)) } ?? Date(),
                    lastMessagePreview: TGSStickerDecoder.humanReadablePreview(latest?.body ?? "")
                )
                try? await store.upsertConversation(created)
                let refetched = (try? await store.fetchConversations(accountID: accountID))?.first(where: { $0.remoteID == convRemoteID })
                conv = refetched ?? created
            }

            let mapped = NativeProtocolMapper.toMessages(
                items,
                accountID: accountID,
                conversationID: conv.id,
                providerID: providerID
            )
            if providerID == .telegram {
                Logger(subsystem: "enotix.MultumChat", category: "TelegramDiag").info("persistNativeMessages enter conv=\(convRemoteID, privacy: .public) convID=\(conv.id.uuidString, privacy: .public) selected=\(self.selectedConversationID?.uuidString ?? "nil", privacy: .public) mapped=\(mapped.count)")
            }
            if !mapped.isEmpty {
                do {
                    try await store.upsertMessages(mapped)
                    self.scheduleAutoForwardIfNeeded(for: mapped)
                } catch {
                    Logger(subsystem: "enotix.MultumChat", category: "TelegramDiag").error("upsertMessages failed conv=\(convRemoteID, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
                if let latest = mapped.max(by: { $0.timestamp < $1.timestamp }),
                   latest.timestamp >= conv.lastMessageAt {
                    var updatedConv = conv
                    let rawPreview = latest.body.isEmpty
                        ? (latest.attachments.first.map { TGSStickerDecoder.attachmentPreviewLabel(filename: $0.filename, mimeType: $0.mimeType) } ?? "")
                        : TGSStickerDecoder.humanReadablePreview(latest.body)
                    let formattedPreview = Self.formatGroupPreview(
                        rawPreview,
                        senderName: latest.senderName,
                        isOutgoing: latest.isOutgoing,
                        isGroup: conv.isGroup
                    )
                    if !formattedPreview.isEmpty,
                       latest.timestamp != conv.lastMessageAt || formattedPreview != conv.lastMessagePreview {
                        updatedConv.lastMessageAt = latest.timestamp
                        updatedConv.lastMessagePreview = formattedPreview
                        try? await store.upsertConversation(updatedConv)
                        anyConversationChanged = true
                    }
                }
                // Native history batches can omit replies and newer live arrivals.
                // Actual deletions have a dedicated onMessageDeleted callback.
                if let selected = self.selectedConversation,
                   self.joinedConversations(for: selected).contains(where: { $0.id == conv.id }) {
                    touchedSelected = true
                    if mapped.contains(where: { !$0.isOutgoing }) {
                        selectedHasIncoming = true
                    }
                }
            }
        }

        if anyConversationChanged, let updated = try? await store.fetchConversations(), updated != conversations {
            let previous = Dictionary(conversations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            conversations = updated
            for conversation in updated where ConversationRefreshPolicy.shouldRefresh(conversation, previous: previous[conversation.id]) {
                requestConversationRefresh(conversation)
            }
        }

        if touchedSelected, let selID = self.selectedConversationID {
            self.isLoadingMessages = false
            let olderRequest = self.activeOlderHistoryRequest
            let olderLimit = olderRequest?.conversationID == selID ? olderRequest?.limit ?? 0 : 0
            let fetchLimit = max(self.messages.count, self.initialMessagePageSize, olderLimit)
            let fetched = (try? await fetchMergedMessages(for: selID, limit: fetchLimit, using: store)) ?? self.messages
            let updated = mergedVisibleSnapshot(fetched, for: selID)
            let latestTS = updated.last?.timestamp.timeIntervalSince1970 ?? 0
            Logger(subsystem: "enotix.MultumChat", category: "TelegramDiag").info("persistNativeMessages selected=\(selID.uuidString, privacy: .public) incomingPayloads=\(payloads.count) mergedCount=\(updated.count) latestTS=\(latestTS) latestOut=\(updated.last?.isOutgoing ?? false) latestBodyLen=\(updated.last?.body.count ?? 0)")
            guard self.selectedConversationID == selID else { return }
            if !updated.isEmpty || self.messages.isEmpty {
                if self.messages != updated {
                    self.messages = updated
                }
                self.cacheMessages(updated, for: selID)
                self.hasMoreLocalMessagesByConversation[selID] = updated.count >= fetchLimit
            }
            if let request = olderRequest, request.conversationID == selID, self.joinedHistoryLoadID != selID,
               let first = updated.first, first.timestamp < request.oldest {
                self.isLoadingOlderMessages = false
                self.activeOlderLoadToken = nil
                self.activeOlderHistoryRequest = nil
            }
            self.scheduleMediaPrefetch(for: selID)
            Task { @MainActor [weak self] in
                guard let self, self.selectedConversationID == selID else { return }
                await self.updateSmartReplies(for: updated, conversationID: selID)
            }
            guard selectedConversationID == selID else { return }
            if self.isSelectedChatNearBottom,
               let conv = self.selectedConversation,
               (selectedHasIncoming || conv.unreadCount > 0) {
                try? await store.markConversationRead(conversationID: selID)
                if let idx = self.conversations.firstIndex(where: { $0.id == selID }) {
                    self.conversations[idx].unreadCount = 0
                }
                if let acc = self.account(for: conv.accountID),
                   !acc.isDemo,
                   let desc = self.registry.descriptor(for: acc.providerID),
                   desc.authStrategy == .qrOrPhone {
                    self.nativeProtocols.markConversationRead(account: acc, conversation: conv, messages: self.messages)
                }
            }
        }
        self.scheduleDebouncedReload()
    }

    func enqueueNativePersistence(_ work: @escaping @MainActor () async -> Void) {
        let previous = pendingNativePersistence
        pendingNativePersistence = Task { @MainActor in
            await previous?.value
            await work()
        }
    }

    func scheduleDebouncedReload() {
        reloadDebounceTask?.cancel()
        reloadDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self else { return }
            await self.reloadAll()
        }
    }

    func wireNativeProtocolCallbacks(store: SQLiteStore) {
        nativeProtocols.onAccountIdentifierDetected = { [weak self] accountID, detectedID in
            Task { @MainActor in
                await self?.updateAccountIdentifier(accountID: accountID, identifier: detectedID)
            }
        }

        nativeProtocols.onConnectionStateChange = { [weak self] accountID, isConnected in
            guard let self else { return }
            if isConnected {
                self.markAccountConnected(accountID)
                let selectedIDs = self.selectedConversation.map { Set(self.joinedConversations(for: $0).map(\.id)) } ?? []
                for conversation in self.conversations where conversation.accountID == accountID
                    && (conversation.unreadCount > 0 || selectedIDs.contains(conversation.id)) {
                    self.requestConversationRefresh(conversation)
                }
                if let conversation = self.selectedConversation, conversation.accountID == accountID,
                   let account = self.account(for: accountID) {
                    self.nativeProtocols.restoreIncompleteMessages(account: account, conversation: conversation, messages: self.messages)
                }
            } else {
                self.markAccountDisconnected(accountID)
            }
        }

        nativeProtocols.onSyncStatusChange = { [weak self] accountID, isSyncingNow, errorText in
            guard let self else { return }
            let acc = self.account(for: accountID)
            let label = acc.flatMap { self.registry.descriptor(for: $0.providerID)?.displayName } ?? "Native"
            if isSyncingNow {
                self.beginAccountSync(accountID: accountID, providerID: acc?.providerID, label: label)
            } else {
                self.endAccountSync(accountID: accountID)
                if let errorText, !errorText.isEmpty {
                    if Self.isConnectionOrAuthError(errorText) {
                        self.markAccountDisconnected(accountID)
                    }
                    self.lastSyncBanner = "\(label): \(errorText)"
                }
            }
        }

        nativeProtocols.onConversationUpdate = { [weak self] update in
            guard let self else { return }
            if self.account(for: update.accountID) == nil {
                self.bufferedConversationsByAccount[update.accountID, default: []].append(update)
                return
            }
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                await self.persistNativeConversation(update, store: store)
            }
        }

        nativeProtocols.onMessagesReceived = { [weak self] accountID, providerID, payloads in
            guard let self, !payloads.isEmpty else { return }
            if providerID == .telegram {
                Logger(subsystem: "enotix.MultumChat", category: "TelegramDiag").info("onMessagesReceived count=\(payloads.count) firstConv=\(payloads.first?.conversationRemoteID ?? "?", privacy: .public)")
            }
            if self.account(for: accountID) == nil {
                self.bufferedMessagesByAccount[accountID, default: []].append((providerID, payloads))
                return
            }
            if let request = self.activeOlderHistoryRequest,
               self.selectedConversationID == request.conversationID,
               let selected = self.selectedConversation,
               self.joinedConversations(for: selected).contains(where: { member in
                   member.accountID == accountID && payloads.contains(where: { $0.conversationRemoteID == member.remoteID })
               }) {
                let previous = self.pendingOlderNativePersistence
                self.pendingOlderNativePersistence = Task(priority: .userInitiated) { @MainActor [weak self] in
                    await previous?.value
                    guard let self else { return }
                    await self.persistNativeMessages(accountID: accountID, providerID: providerID, payloads: payloads, store: store)
                }
            } else {
                self.enqueueNativePersistence { [weak self] in
                    guard let self else { return }
                    await self.persistNativeMessages(accountID: accountID, providerID: providerID, payloads: payloads, store: store)
                }
            }
        }

        nativeProtocols.onReactionReceived = { [weak self] accountID, payload in
            guard let self else { return }
            let reaction = payload.toMessageReaction()
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                if let convID = try? await store.applyReaction(
                    accountID: accountID,
                    targetMessageRemoteID: payload.targetMessageRemoteID,
                    reaction: reaction
                ) {
                    if convID == self.selectedConversationID {
                        await self.refreshSelectedMessages(conversationID: convID)
                        if self.isSelectedChatNearBottom,
                           let conv = self.selectedConversation,
                           let acc = self.account(for: conv.accountID),
                           !acc.isDemo {
                            self.nativeProtocols.markConversationRead(account: acc, conversation: conv, messages: self.messages)
                        }
                    } else if !reaction.isFromMe,
                              var conv = self.conversations.first(where: { $0.id == convID }) {
                        let preview = conv.isGroup && !reaction.senderName.isEmpty
                            ? "\(reaction.senderName): \(reaction.emoji)"
                            : "\(reaction.emoji) Reacted to your message"
                        conv.lastMessagePreview = preview
                        conv.lastMessageAt = max(conv.lastMessageAt, reaction.timestamp)
                        conv.unreadCount += 1
                        try? await store.upsertConversation(conv, authoritativePreview: true)
                        self.scheduleDebouncedReload()
                    }
                }
            }
        }

        nativeProtocols.onMessageReactionsReplaced = { [weak self] accountID, _, messageRemoteID, payloads in
            guard let self else { return }
            let reactions = payloads.map { $0.toMessageReaction() }
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                let existingKeys: Set<String> = Set(
                    self.recentMessagesCache.values
                        .lazy
                        .flatMap { $0 }
                        .filter { $0.accountID == accountID && $0.remoteID == messageRemoteID }
                        .flatMap(\.reactions)
                        .map { "\($0.senderID)|\($0.emoji)" }
                )
                if let convID = try? await store.replaceReactions(
                    accountID: accountID,
                    targetMessageRemoteID: messageRemoteID,
                    reactions: reactions
                ) {
                    if convID == self.selectedConversationID {
                        await self.refreshSelectedMessages(conversationID: convID)
                        if self.isSelectedChatNearBottom,
                           let conv = self.selectedConversation,
                           let acc = self.account(for: conv.accountID),
                           !acc.isDemo {
                            self.nativeProtocols.markConversationRead(account: acc, conversation: conv, messages: self.messages)
                        }
                    } else if let added = reactions.last(where: { !$0.isFromMe && !existingKeys.contains("\($0.senderID)|\($0.emoji)") }),
                              var conv = self.conversations.first(where: { $0.id == convID }) {
                        let preview = conv.isGroup && !added.senderName.isEmpty
                            ? "\(added.senderName): \(added.emoji)"
                            : "\(added.emoji) Reacted to your message"
                        conv.lastMessagePreview = preview
                        conv.lastMessageAt = max(conv.lastMessageAt, added.timestamp)
                        conv.unreadCount += 1
                        try? await store.upsertConversation(conv, authoritativePreview: true)
                        self.scheduleDebouncedReload()
                    }
                }
            }
        }

        nativeProtocols.onMessageDeleted = { [weak self] accountID, _, messageRemoteID in
            guard let self else { return }
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                if let convID = try? await store.deleteMessage(accountID: accountID, remoteID: messageRemoteID) {
                    // A joined chat can display this account's message under
                    // another conversation's selection. Remote deletion is explicit.
                    self.messages.removeAll { $0.accountID == accountID && $0.remoteID == messageRemoteID }
                    self.recentMessagesCache.removeValue(forKey: convID)
                    self.scheduleDebouncedReload()
                }
            }
        }

        nativeProtocols.onReceiptReceived = { [weak self] accountID, receipt in
            guard let self,
                  let status = MessageDeliveryStatus(rawValue: receipt.status) else { return }
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                if let affected = try? await store.updateDeliveryStatus(
                    accountID: accountID,
                    remoteIDs: receipt.messageRemoteIDs,
                    status: status
                ), let selID = self.selectedConversationID, affected.contains(selID) {
                    await self.refreshSelectedMessages(conversationID: selID)
                }
            }
        }

        nativeProtocols.onOutboxRead = { [weak self] accountID, chatRemoteID, maxMessageID in
            guard let self else { return }
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                if let convID = try? await store.markOutgoingReadUpTo(
                    accountID: accountID,
                    conversationRemoteID: chatRemoteID,
                    maxNumericMessageID: maxMessageID
                ), convID == self.selectedConversationID {
                    await self.refreshSelectedMessages(conversationID: convID)
                }
            }
        }

        nativeProtocols.onInboxRead = { [weak self] accountID, chatRemoteID, unreadCount in
            guard let self else { return }
            let clamped = max(0, unreadCount)
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                var convID = self.conversations.first(where: { $0.accountID == accountID && $0.remoteID == chatRemoteID })?.id
                if convID == nil {
                    let fetched = try? await store.fetchConversations(accountID: accountID)
                    convID = fetched?.first(where: { $0.remoteID == chatRemoteID })?.id
                }
                guard let convID else { return }
                try? await store.setConversationUnreadCount(conversationID: convID, unreadCount: clamped)
                if let idx = self.conversations.firstIndex(where: { $0.id == convID }) {
                    let previous = self.conversations[idx]
                    self.conversations[idx].unreadCount = clamped
                    if ConversationRefreshPolicy.shouldRefresh(self.conversations[idx], previous: previous) {
                        self.requestConversationRefresh(self.conversations[idx])
                    }
                }
                self.scheduleDebouncedReload()
            }
        }

        nativeProtocols.onArchiveStateChanged = { [weak self] accountID, chatRemoteID, archived in
            guard let self else { return }
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                try? await store.setConversationArchived(
                    accountID: accountID,
                    remoteID: chatRemoteID,
                    archived: archived
                )
                self.scheduleDebouncedReload()
            }
        }

        nativeProtocols.onPinStateChanged = { [weak self] accountID, chatRemoteID, pinned in
            guard let self else { return }
            self.enqueueNativePersistence { [weak self] in
                guard let self else { return }
                try? await store.setConversationPinned(
                    accountID: accountID,
                    remoteID: chatRemoteID,
                    pinned: pinned
                )
                self.scheduleDebouncedReload()
            }
        }

        nativeProtocols.onPresenceChanged = { [weak self] accountID, chatRemoteID, presence in
            guard let self else { return }
            if let idx = self.conversations.firstIndex(where: {
                $0.accountID == accountID && $0.remoteID == chatRemoteID
            }) {
                self.conversations[idx].presence = presence
                self.rebuildSidebarConversations()
            }
            self.enqueueNativePersistence { [weak self] in
                guard self != nil else { return }
                try? await store.updateConversationPresence(
                    accountID: accountID,
                    remoteID: chatRemoteID,
                    presence: presence
                )
            }
        }

        nativeProtocols.onIncomingCall = { [weak self] accountID, providerID, chatRemoteID, peerName, callID, isVideo in
            guard let self else { return }
            let matchedConv = self.conversations.first(where: {
                $0.accountID == accountID && $0.remoteID == chatRemoteID
            })
            let mediaKind: CallMediaKind = isVideo ? .video : .audio
            let session = CallSession(
                accountID: accountID,
                providerID: providerID,
                conversationID: matchedConv?.id ?? UUID(),
                peerName: matchedConv?.title ?? peerName,
                mediaKind: mediaKind,
                state: .ringing,
                remoteCallID: callID,
                peerRemoteID: chatRemoteID,
                isIncoming: true
            )
            self.callCoordinator.presentIncomingCall(session)

            if let acc = self.account(for: accountID) {
                let notifyConv = matchedConv ?? Conversation(
                    accountID: accountID,
                    providerID: providerID,
                    remoteID: chatRemoteID,
                    title: peerName
                )
                let callNote = Message(
                    conversationID: notifyConv.id,
                    accountID: accountID,
                    providerID: providerID,
                    remoteID: "call-notify-\(callID)",
                    senderID: chatRemoteID,
                    senderName: peerName,
                    body: isVideo ? "Incoming video call" : "Incoming voice call",
                    isOutgoing: false
                )
                let provName = self.registry.descriptor(for: providerID)?.displayName ?? providerID.rawValue
                Task {
                    _ = await self.notificationCoordinator.notifyIfAllowed(
                        account: acc,
                        conversation: notifyConv,
                        message: callNote,
                        providerName: provName
                    )
                }
            }
        }

        nativeProtocols.onCallReady = { [weak self] accountID, payload in
            guard let self else { return }
            self.remoteCallVideoFrame = nil
            self.telegramVoIP.onEmitSignalingData = { [weak self] callID, dataBase64 in
                Task { @MainActor in
                    self?.nativeProtocols.sendCallSignalingData(
                        accountID: accountID,
                        callID: callID,
                        dataBase64: dataBase64
                    )
                }
            }
            self.telegramVoIP.onRemoteVideoFrame = { [weak self] image in
                Task { @MainActor in
                    self?.remoteCallVideoFrame = image
                }
            }
            self.telegramVoIP.start(payload: payload)
        }

        nativeProtocols.onCallSignalingData = { [weak self] _, callID, dataBase64 in
            self?.telegramVoIP.receiveSignalingData(callID: callID, dataBase64: dataBase64)
        }

        nativeProtocols.onCallEnded = { [weak self] _, callID, reason in
            guard let self else { return }
            self.isJokeVoiceEnabled = false
            self.isCallAllMuted = false
            self.remoteCallVideoFrame = nil
            self.telegramVoIP.stop()
            guard let current = self.callCoordinator.activeSession,
                  current.remoteCallID == callID else { return }
            self.callCoordinator.endCall(notifyRemote: false)
            switch reason {
            case "offline":
                self.lastSyncBanner = "User is offline — call ended"
            case "missed":
                self.lastSyncBanner = "No answer — call ended"
            case "busy":
                self.lastSyncBanner = "User is busy"
            default:
                break
            }
        }
    }

    func refreshReceiptStatuses(conversation: Conversation) async {
        guard let store, let account = account(for: conversation.accountID), !account.isDemo,
              let receipts = registry.provider(for: account.providerID) as? any MessageReceiptRefreshing else { return }
        let generation = conversationSelectionGeneration
        do {
            let local = try await store.fetchMessages(conversationID: conversation.id, limit: 500)
            let waiting = Set(local.filter { $0.isOutgoing && ($0.deliveryStatus == .sent || $0.deliveryStatus == .delivered) }.map(\.remoteID))
            guard !waiting.isEmpty else { return }
            let updated = try await receipts.refreshMessageReceipts(account: account, conversation: conversation,
                                                                      messages: local, credentials: keychain.load(for: account.id))
            let read = updated.filter { $0.isOutgoing && $0.deliveryStatus == .read && waiting.contains($0.remoteID) }.map(\.remoteID)
            guard !read.isEmpty else { return }
            _ = try await store.updateDeliveryStatus(accountID: account.id, remoteIDs: read, status: .read)
            if selectedConversationID == conversation.id, conversationSelectionGeneration == generation {
                await refreshSelectedMessages(conversationID: conversation.id)
            }
        } catch {
            // Receipts can be hidden by the recipient or unavailable independently of history.
        }
    }

    func startLiveReceiverIfNeeded(account: Account) {
        guard !account.isDemo, liveReceiverTasks[account.id] == nil, let store,
              let provider = registry.provider(for: account.providerID) as? any LiveMessageReceiving else { return }
        let credentials = keychain.load(for: account.id)
        let notifyAfter = Date()
        liveReceiverTasks[account.id] = Task { @MainActor [weak self] in
            do {
                try await provider.startReceivingMessages(account: account, credentials: credentials, store: store) { [weak self] conversationID, fresh in
                    Task { @MainActor [weak self] in
                        await self?.didSaveLiveMessages(accountID: account.id, conversationID: conversationID, fresh: fresh, notifyAfter: notifyAfter)
                    }
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.liveReceiverTasks.removeValue(forKey: account.id)
                self.lastSyncBanner = "\(provider.descriptor.displayName) connection: \(error.localizedDescription)"
            }
        }
    }

    func didSaveLiveMessages(accountID: UUID, conversationID: UUID, fresh: [Message], notifyAfter: Date) async {
        guard let store, let account = account(for: accountID) else { return }
        // Coalesce bursts from account-wide inbox snapshots instead of fetching
        // the full sidebar once for every changed conversation.
        scheduleDebouncedReload()
        if failedMessageLoadConversationID == conversationID {
            failedMessageLoadConversationID = nil
            lastSyncBanner = nil
        }
        if selectedConversationID == conversationID {
            isLoadingMessages = false
            await refreshSelectedMessages(conversationID: conversationID)
            if selectedConversationID == conversationID, !fresh.isEmpty {
                await markVisibleConversationRead()
            }
        } else if fresh.contains(where: { $0.timestamp >= notifyAfter }),
                  let conversation = try? await store.fetchConversations(accountID: accountID).first(where: { $0.id == conversationID }) {
            // Initial inbox snapshots may contain old messages. Save them, but do
            // not produce a burst of historical notifications when reconnecting.
            for message in fresh where message.timestamp >= notifyAfter {
                await notificationCoordinator.notifyIfAllowed(account: account, conversation: conversation, message: message,
                    providerName: registry.descriptor(for: account.providerID)?.displayName ?? account.providerID.rawValue)
            }
        }
    }

    func shouldUseWebBridge(for account: Account, descriptor: ProviderDescriptor) -> Bool {
        if registry.provider(for: account.providerID) is any LocalClientProvider { return false }
        guard descriptor.webLoginURL != nil else { return false }
        let creds = keychain.load(for: account.id)
        if account.providerID == .teams && TeamsChatServiceClient.hasNativeToken(creds) {
            return false
        }
        let token = creds.secrets["accessToken", default: ""]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty
    }

    func syncProviderAccount(
        _ account: Account,
        provider: any MessengerProvider,
        descriptor: ProviderDescriptor,
        credentials: AccountCredentials
    ) {
        guard let store else { return }
        startLiveReceiverIfNeeded(account: account)
        beginAccountSync(accountID: account.id, providerID: account.providerID, label: descriptor.displayName)
        Task {
            defer { self.endAccountSync(accountID: account.id) }
            do {
                let synced = try await provider.syncConversations(account: account, credentials: credentials)
                guard !self.refreshingAccountIDs.contains(account.id) else { return }
                for conv in synced {
                    try await store.upsertConversation(conv, authoritativePreview: provider is any AuthoritativeConversationPreviewProviding)
                }
                self.markAccountConnected(account.id)
                await self.reloadAll()
                if let selected = self.selectedConversation, selected.accountID == account.id {
                    let messages = try await provider.syncMessages(account: account, conversation: selected, credentials: credentials)
                    if !messages.isEmpty { try await store.upsertMessages(messages) }
                    await self.reloadAll()
                }
            } catch {
                self.markAccountDisconnected(account.id)
                self.lastSyncBanner = "\(descriptor.displayName) sync error: \(error.localizedDescription)"
            }
        }
    }

    public func syncWebAccounts() {
        let liveWebAccounts = accounts.filter { !$0.isDemo && $0.isActive }
        for acc in liveWebAccounts {
            guard let desc = registry.descriptor(for: acc.providerID),
                  shouldUseWebBridge(for: acc, descriptor: desc) else { continue }
            syncWebAccount(acc, descriptor: desc)
        }
    }

    public func syncWebAccount(id: UUID) {
        guard let acc = account(for: id),
              !acc.isDemo,
              let desc = registry.descriptor(for: acc.providerID) else { return }
        if shouldUseWebBridge(for: acc, descriptor: desc) {
            syncWebAccount(acc, descriptor: desc)
        } else if let provider = registry.provider(for: acc.providerID) {
            let creds = keychain.load(for: acc.id)
            syncProviderAccount(acc, provider: provider, descriptor: desc, credentials: creds)
        }
    }

    public func updateAccount(
        id: UUID,
        displayName: String,
        identifier: String,
        notificationsEnabled: Bool,
        config: [String: String],
        secrets: [String: String]
    ) async {
        guard let store, var acc = account(for: id) else { return }
        let keychainStore = self.keychain
        acc.displayName = displayName
        acc.accountIdentifier = identifier
        acc.notificationsEnabled = notificationsEnabled
        acc.config = config
        do {
            let creds = try await Task.detached(priority: .userInitiated) {
                try keychainStore.update(for: id) { current in
                    if let token = secrets["accessToken"], token != current.secrets["accessToken"] {
                        current.secrets.removeValue(forKey: "accessTokenExpiresAt")
                    }
                    for (key, value) in secrets {
                        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
                        if value.isEmpty { current.secrets.removeValue(forKey: key) }
                        else { current.secrets[key] = value }
                    }
                }
            }.value
            try await store.upsertAccount(acc)
            await reloadAll()

            guard !acc.isDemo, let desc = registry.descriptor(for: acc.providerID) else { return }
            if desc.authStrategy == .qrOrPhone {
                nativeProtocols.connect(account: acc)
            } else if shouldUseWebBridge(for: acc, descriptor: desc) {
                syncWebAccount(acc, descriptor: desc)
            } else if let provider = registry.provider(for: acc.providerID) {
                syncProviderAccount(acc, provider: provider, descriptor: desc, credentials: creds)
            }
        } catch {
            lastSyncBanner = "Update account error: \(error.localizedDescription)"
        }
    }

    public func updateAccountIdentifier(accountID: UUID, identifier: String) async {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let store,
              var acc = account(for: accountID),
              acc.accountIdentifier != trimmed else { return }
        acc.accountIdentifier = trimmed
        try? await store.upsertAccount(acc)
        await reloadAll()
    }

    func beginAccountSync(
        accountID: UUID,
        providerID: ProviderID? = nil,
        label: String? = nil,
        detail: String? = nil
    ) {
        let acc = account(for: accountID)
        let resolvedProviderID = providerID ?? acc?.providerID ?? .whatsapp
        let resolvedProviderName = registry.descriptor(for: resolvedProviderID)?.displayName
            ?? label
            ?? resolvedProviderID.rawValue
        let resolvedAccountName = acc?.displayName ?? resolvedProviderName
        let resolvedDetail = detail ?? "Synchronizing \(resolvedProviderName) chats..."
        syncingAccounts[accountID] = SyncingAccountNotice(
            id: accountID,
            providerID: resolvedProviderID,
            accountName: resolvedAccountName,
            providerName: resolvedProviderName,
            detail: resolvedDetail
        )
        refreshSyncStatusMessage()
    }

    func endAccountSync(accountID: UUID) {
        syncingAccounts.removeValue(forKey: accountID)
        refreshSyncStatusMessage()
    }

    func refreshSyncStatusMessage() {
        let labels = syncingAccounts.values.map(\.providerName).sorted()
        if labels.isEmpty {
            syncStatusMessage = nil
        } else {
            syncStatusMessage = "Syncing \(labels.joined(separator: ", ")) chats..."
        }
    }

    func syncWebAccount(_ account: Account, descriptor: ProviderDescriptor) {
        guard let store else { return }
        beginAccountSync(accountID: account.id, providerID: descriptor.id, label: descriptor.displayName)
        let savedCookies = keychain.load(for: account.id).cookies

        webBridge.syncConversations(account: account, descriptor: descriptor, cookies: savedCookies) { [weak self] result in
            guard let self else { return }
            self.endAccountSync(accountID: account.id)
            if let note = result.statusNote {
                if Self.isConnectionOrAuthError(note) {
                    self.markAccountDisconnected(account.id)
                }
                self.lastSyncBanner = note
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(6))
                    if self?.lastSyncBanner == note {
                        self?.lastSyncBanner = nil
                    }
                }
            } else {
                self.markAccountConnected(account.id)
            }
            guard !result.conversations.isEmpty else { return }

            self.lastSyncBanner = nil
            Task {
                for conv in result.conversations {
                    var toSave = conv
                    if toSave.lastMessagePreview.isEmpty,
                       let existing = self.conversations.first(where: { $0.accountID == conv.accountID && $0.remoteID == conv.remoteID }),
                       !existing.lastMessagePreview.isEmpty {
                        toSave.lastMessageAt = existing.lastMessageAt
                        toSave.lastMessagePreview = existing.lastMessagePreview
                    }
                    try? await store.upsertConversation(toSave)
                }
                await self.reloadAll()

                if let selID = self.selectedConversationID, self.messages.isEmpty {
                    await self.selectConversation(selID)
                }
            }
        }
    }
}
