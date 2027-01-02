import Foundation
import Testing
@testable import MultumCore

@Suite("AIProviderSettings Tests")
struct AIProviderSettingsTests {
    @Test("Default models match latest cost-effective generation")
    func defaultModels() {
        #expect(AIProviderID.openai.defaultModel == "gpt-6-luna")
        #expect(AIProviderID.gemini.defaultModel == "gemini-3.5-flash-lite")
        #expect(AIProviderID.claude.defaultModel == "claude-haiku-5-5")
        for provider in AIProviderID.allCases {
            #expect(provider.availableModels.contains(where: { $0.id == provider.defaultModel }))
        }
    }

    @Test("In-memory AIKeychainStore isolates keys per provider")
    func keychainIsolation() throws {
        let store = AIKeychainStore(service: "test.ai.keys", inMemoryOnly: true)
        try store.saveAPIKey("sk-openai-test", for: .openai)
        try store.saveAPIKey("AIza-gemini-test", for: .gemini)
        #expect(store.loadAPIKey(for: .openai) == "sk-openai-test")
        #expect(store.loadAPIKey(for: .gemini) == "AIza-gemini-test")
        #expect(store.loadAPIKey(for: .claude).isEmpty)

        try store.saveAPIKey("   ", for: .openai)
        #expect(store.loadAPIKey(for: .openai).isEmpty)
    }

    @Test("Request builder uses headers and never puts Gemini API key in URL")
    func requestSecurityAndEndpoints() throws {
        let client = AIProviderClient()

        let openAI = try client.buildRequest(provider: .openai, apiKey: "sk-123", model: "gpt-6-luna", prompt: "hi", maxOutputTokens: 10)
        #expect(openAI.url?.absoluteString == "https://api.openai.com/v1/responses")
        #expect(openAI.value(forHTTPHeaderField: "Authorization") == "Bearer sk-123")

        let gemini = try client.buildRequest(provider: .gemini, apiKey: "AIza-secret", model: "gemini-3.5-flash-lite", prompt: "hi", maxOutputTokens: 10)
        #expect(gemini.url?.absoluteString.contains("AIza-secret") == false)
        #expect(gemini.value(forHTTPHeaderField: "x-goog-api-key") == "AIza-secret")

        let claude = try client.buildRequest(provider: .claude, apiKey: "sk-ant-123", model: "claude-haiku-5-5", prompt: "hi", maxOutputTokens: 10)
        #expect(claude.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(claude.value(forHTTPHeaderField: "x-api-key") == "sk-ant-123")
    }

    @Test("HTTP error mapping separates credential, model, and quota errors")
    func httpErrorMapping() {
        let invalidJSON = Data(#"{"error":{"message":"Bad key"}}"#.utf8)
        #expect(AIProviderClient.mapHTTPError(statusCode: 401, data: invalidJSON) == .invalidAPIKey("Bad key"))
        #expect(AIProviderClient.mapHTTPError(statusCode: 404, data: invalidJSON) == .modelUnavailable("Bad key"))
        #expect(AIProviderClient.mapHTTPError(statusCode: 429, data: invalidJSON) == .quotaExceeded("Bad key"))
    }

    @Test("Quick reply parser handles JSON arrays and bullet lists")
    func quickReplyParsing() {
        let jsonReplies = AIProviderClient.parseQuickReplies("[\"Sounds good!\", \"Let me check.\", \"Thanks!\"]")
        #expect(jsonReplies == ["Sounds good!", "Let me check.", "Thanks!"])

        let bulletReplies = AIProviderClient.parseQuickReplies("- Sounds good\n- Will check\n- Thanks\n- Extra")
        #expect(bulletReplies == ["Sounds good", "Will check", "Thanks"])
    }
}
