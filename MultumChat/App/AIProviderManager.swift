import Foundation
import CryptoKit
import Observation
import MultumCore

public enum AIKeyValidationState: Equatable, Sendable {
    case idle
    case validating
    case valid
    case failed(String)
}

@Observable
@MainActor
public final class AIProviderManager {
    public static let shared = AIProviderManager()

    private let defaults: UserDefaults
    private let keychain: AIKeychainStore
    private let client: AIProviderClient

    private static let activeProviderKey = "multum.ai.activeProvider"
    private static let modelKeyPrefix = "multum.ai.model."
    private static let validatedKeyPrefix = "multum.ai.validatedFingerprint."

    public private(set) var activeProviderID: AIProviderID?
    public private(set) var selectedModels: [AIProviderID: String] = [:]
    public private(set) var apiKeys: [AIProviderID: String] = [:]
    public private(set) var validationStates: [AIProviderID: AIKeyValidationState] = [:]
    public private(set) var configVersion: Int = 0

    public var onConfigChanged: (() -> Void)?

    private var validationTasks: [AIProviderID: Task<Void, Never>] = [:]
    private var validationGenerations: [AIProviderID: Int] = [:]

    public init(
        defaults: UserDefaults = .standard,
        keychain: AIKeychainStore = .shared,
        client: AIProviderClient = AIProviderClient()
    ) {
        self.defaults = defaults
        self.keychain = keychain
        self.client = client

        if let raw = defaults.string(forKey: Self.activeProviderKey),
           let provider = AIProviderID(rawValue: raw) {
            self.activeProviderID = provider
        }

        for provider in AIProviderID.allCases {
            let storedModel = defaults.string(forKey: Self.modelKeyPrefix + provider.rawValue)
            selectedModels[provider] = (storedModel?.isEmpty == false) ? storedModel! : provider.defaultModel
            let key = keychain.loadAPIKey(for: provider)
            apiKeys[provider] = key
            let storedFingerprint = defaults.string(forKey: Self.validatedKeyPrefix + provider.rawValue)
            let currentFingerprint = Self.fingerprint(key: key, model: selectedModels[provider]!)
            if !key.isEmpty, storedFingerprint == currentFingerprint {
                validationStates[provider] = .valid
            } else {
                validationStates[provider] = .idle
                if activeProviderID == provider {
                    activeProviderID = nil
                    defaults.removeObject(forKey: Self.activeProviderKey)
                }
            }
        }
    }

    public func model(for provider: AIProviderID) -> String {
        selectedModels[provider] ?? provider.defaultModel
    }

    public func apiKey(for provider: AIProviderID) -> String {
        apiKeys[provider] ?? ""
    }

    public func validationState(for provider: AIProviderID) -> AIKeyValidationState {
        validationStates[provider] ?? .idle
    }

    public func canActivate(_ provider: AIProviderID) -> Bool {
        !apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && validationState(for: provider) == .valid
    }

    public func activeConfiguration() -> (provider: AIProviderID, apiKey: String, model: String, snapshot: AIProviderConfigSnapshot)? {
        guard let provider = activeProviderID else { return nil }
        let key = apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        let selectedModel = model(for: provider)
        return (
            provider: provider,
            apiKey: key,
            model: selectedModel,
            snapshot: AIProviderConfigSnapshot(provider: provider, model: selectedModel, apiKey: key)
        )
    }

    public func updateAPIKey(_ newKey: String, for provider: AIProviderID) {
        let trimmed = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        validationTasks[provider]?.cancel()
        validationGenerations[provider, default: 0] += 1

        do {
            try keychain.saveAPIKey(trimmed, for: provider)
        } catch {
            validationStates[provider] = .failed(error.localizedDescription)
            return
        }

        apiKeys[provider] = newKey
        defaults.removeObject(forKey: Self.validatedKeyPrefix + provider.rawValue)

        if activeProviderID == provider {
            activeProviderID = nil
            defaults.removeObject(forKey: Self.activeProviderKey)
        }
        notifyConfigChanged()

        guard !trimmed.isEmpty else {
            validationStates[provider] = .idle
            return
        }

        let generation = validationGenerations[provider]!
        let selectedModel = model(for: provider)
        validationStates[provider] = .validating
        validationTasks[provider] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(650))
            guard !Task.isCancelled, let self else { return }
            await self.runValidation(provider: provider, apiKey: trimmed, model: selectedModel, generation: generation)
        }
    }

    public func updateModel(_ newModel: String, for provider: AIProviderID) {
        guard selectedModels[provider] != newModel else { return }
        selectedModels[provider] = newModel
        defaults.set(newModel, forKey: Self.modelKeyPrefix + provider.rawValue)
        defaults.removeObject(forKey: Self.validatedKeyPrefix + provider.rawValue)

        validationTasks[provider]?.cancel()
        validationGenerations[provider, default: 0] += 1

        if activeProviderID == provider {
            activeProviderID = nil
            defaults.removeObject(forKey: Self.activeProviderKey)
        }
        notifyConfigChanged()

        let key = apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            validationStates[provider] = .idle
            return
        }

        let generation = validationGenerations[provider]!
        validationStates[provider] = .validating
        validationTasks[provider] = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            await self.runValidation(provider: provider, apiKey: key, model: newModel, generation: generation)
        }
    }

    public func revalidateNow(for provider: AIProviderID) {
        let key = apiKey(for: provider).trimmingCharacters(in: .whitespacesAndNewlines)
        validationTasks[provider]?.cancel()
        validationGenerations[provider, default: 0] += 1
        guard !key.isEmpty else {
            validationStates[provider] = .idle
            return
        }
        let generation = validationGenerations[provider]!
        let selectedModel = model(for: provider)
        validationStates[provider] = .validating
        validationTasks[provider] = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            await self.runValidation(provider: provider, apiKey: key, model: selectedModel, generation: generation)
        }
    }

    public func setActiveProvider(_ provider: AIProviderID, active: Bool) {
        if active {
            guard canActivate(provider) else { return }
            activeProviderID = provider
            defaults.set(provider.rawValue, forKey: Self.activeProviderKey)
        } else if activeProviderID == provider {
            activeProviderID = nil
            defaults.removeObject(forKey: Self.activeProviderKey)
        }
        notifyConfigChanged()
    }

    private func runValidation(provider: AIProviderID, apiKey: String, model: String, generation: Int) async {
        let result = await client.validateAPIKey(provider: provider, apiKey: apiKey, model: model)
        guard !Task.isCancelled, validationGenerations[provider] == generation else { return }
        switch result {
        case .success:
            validationStates[provider] = .valid
            defaults.set(Self.fingerprint(key: apiKey, model: model), forKey: Self.validatedKeyPrefix + provider.rawValue)
        case .failure(let error):
            validationStates[provider] = .failed(error.localizedDescription)
            defaults.removeObject(forKey: Self.validatedKeyPrefix + provider.rawValue)
            if activeProviderID == provider {
                activeProviderID = nil
                defaults.removeObject(forKey: Self.activeProviderKey)
                notifyConfigChanged()
            }
        }
    }

    private func notifyConfigChanged() {
        configVersion += 1
        onConfigChanged?()
    }

    private static func fingerprint(key: String, model: String) -> String {
        let normalized = "\(model)\n\(key.trimmingCharacters(in: .whitespacesAndNewlines))"
        let digest = SHA256.hash(data: Data(normalized.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
