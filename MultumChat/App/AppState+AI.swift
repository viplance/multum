import Foundation
import MultumCore

extension AppState {
    func configureAIProviderUpdates() {
        aiProviders.onConfigChanged = { [weak self] in
            guard let self else { return }
            self.smartRepliesCache.removeAll()
            Task { @MainActor in
                await self.refreshEngineStatus()
                if let convID = self.selectedConversationID, !self.messages.isEmpty {
                    await self.updateSmartReplies(for: self.messages, conversationID: convID)
                }
            }
        }
    }

    func updateSmartReplies(for snapshot: [Message], conversationID: UUID) async {
        let generation = conversationSelectionGeneration
        let configVersion = aiProviders.configVersion
        guard selectedConversationID == conversationID, messages == snapshot else { return }

        let replies: [String]
        let smartRepliesEnabled = UserDefaults.standard.object(forKey: "multum.smartRepliesEnabled") as? Bool ?? true
        if !smartRepliesEnabled {
            replies = []
        } else if let active = aiProviders.activeConfiguration() {
            let language = await intelligenceEngine.conversationLanguage(for: snapshot)
            if let cloudReplies = try? await aiClient.quickReplies(
                messages: snapshot,
                language: language,
                provider: active.provider,
                apiKey: active.apiKey,
                model: active.model
            ), !cloudReplies.isEmpty {
                replies = cloudReplies
            } else {
                replies = await intelligenceEngine.quickReplies(for: snapshot)
            }
        } else {
            replies = await intelligenceEngine.quickReplies(for: snapshot)
        }

        guard selectedConversationID == conversationID,
              conversationSelectionGeneration == generation,
              aiProviders.configVersion == configVersion,
              messages == snapshot else { return }
        smartRepliesCache[conversationID] = replies
        smartReplies = replies
        isGeneratingSmartReplies = false
    }

    public func refreshEngineStatus() async {
        if let active = aiProviders.activeConfiguration() {
            engineStatusText = "\(active.provider.displayName) · \(active.model)"
        } else {
            engineStatusText = await intelligenceEngine.engineStatus
        }
    }

    public func summarizeSelectedConversation() async {
        guard let conv = selectedConversation, let store, !isSummarizing else { return }
        let generation = conversationSelectionGeneration
        let configVersion = aiProviders.configVersion
        let now = Date()
        let interval = ChatIntelligenceContext.summaryInterval(now: now)
        let fetchStart = min(interval.start, now.addingTimeInterval(-24 * 60 * 60))
        isSummarizing = true
        defer { isSummarizing = false }
        do {
            let periodMessages = try await store.fetchMessages(
                conversationID: conv.id, limit: -1,
                beforeTimestamp: now.addingTimeInterval(0.001), sinceTimestamp: fetchStart
            )
            let result: IntelligenceSummary
            if let active = aiProviders.activeConfiguration() {
                let context = ChatIntelligenceContext.summaryContext(periodMessages, now: now)
                let language = await intelligenceEngine.conversationLanguage(for: context.messages.isEmpty ? periodMessages : context.messages)
                if !context.messages.isEmpty,
                   context.messages.contains(where: { ChatIntelligenceContext.hasSubstantiveText($0.body) }) {
                    do {
                        let summaryText = try await aiClient.summarize(
                            messages: context.messages,
                            conversationTitle: conv.title,
                            language: language,
                            provider: active.provider,
                            apiKey: active.apiKey,
                            model: active.model
                        )
                        guard aiProviders.configVersion == configVersion else { return }
                        let cloudReplies = (try? await aiClient.quickReplies(
                            messages: periodMessages,
                            language: language,
                            provider: active.provider,
                            apiKey: active.apiKey,
                            model: active.model
                        )) ?? []
                        let replies = cloudReplies.isEmpty ? await intelligenceEngine.quickReplies(for: periodMessages) : cloudReplies
                        result = IntelligenceSummary(
                            summaryText: summaryText,
                            suggestedReplies: replies,
                            engineLabel: "\(active.provider.displayName) · \(active.model)",
                            dominantLanguage: language,
                            period: context.interval
                        )
                    } catch {
                        let fallback = await intelligenceEngine.summarize(
                            messages: periodMessages, conversationTitle: conv.title, now: now
                        )
                        result = IntelligenceSummary(
                            summaryText: fallback.summaryText,
                            suggestedReplies: fallback.suggestedReplies,
                            engineLabel: "\(fallback.engineLabel) (Fallback)",
                            dominantLanguage: fallback.dominantLanguage,
                            period: fallback.period
                        )
                    }
                } else {
                    result = await intelligenceEngine.summarize(
                        messages: periodMessages, conversationTitle: conv.title, now: now
                    )
                }
            } else {
                result = await intelligenceEngine.summarize(
                    messages: periodMessages, conversationTitle: conv.title, now: now
                )
            }
            guard selectedConversationID == conv.id,
                  conversationSelectionGeneration == generation,
                  aiProviders.configVersion == configVersion else { return }
            activeSummary = result
        } catch {
            guard selectedConversationID == conv.id, conversationSelectionGeneration == generation else { return }
            lastSyncBanner = error.localizedDescription
        }
    }
}
