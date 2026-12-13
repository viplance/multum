import Foundation
import NaturalLanguage
@preconcurrency import Speech
#if os(macOS)
import AppKit
#else
import UIKit
#endif

public struct VoiceTranscript: Codable, Equatable, Sendable {
    public let text: String
    public let languageCode: String
}

public enum VoiceTranscriptionAction: Equatable, Sendable {
    case openDictationSettings
    case openSpeechPrivacySettings
}

public struct VoiceTranscriptionError: Equatable, Sendable {
    public let message: String
    public let action: VoiceTranscriptionAction?
}

/// Transcribes voice messages on-device using Apple `Speech` (`SFSpeechRecognizer`)
/// and detects the spoken language across candidate device/user locales + `NaturalLanguage`.
@MainActor
public final class VoiceTranscriptionService: ObservableObject {
    public static let shared = VoiceTranscriptionService()

    @Published public private(set) var transcripts: [UUID: VoiceTranscript] = [:]
    @Published public private(set) var transcribingIDs: Set<UUID> = []
    @Published public private(set) var errors: [UUID: VoiceTranscriptionError] = [:]
    @Published public var pendingAutoTranscribeID: UUID?

    private let storeURL: URL

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("MultumChat", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.storeURL = dir.appendingPathComponent("voice-transcripts.json")
        loadFromDisk()
    }

    public func transcribe(attachmentID: UUID, sourceURL: URL) async {
        if transcripts[attachmentID] != nil || transcribingIDs.contains(attachmentID) {
            return
        }

        errors[attachmentID] = nil
        transcribingIDs.insert(attachmentID)
        defer { transcribingIDs.remove(attachmentID) }

        let authStatus = await requestSpeechAuthorization()
        guard authStatus == .authorized else {
            errors[attachmentID] = authorizationError(for: authStatus)
            return
        }

        guard let playableURL = await VoiceMessagePlayer.shared.playableURL(
            attachmentID: attachmentID,
            sourceURL: sourceURL
        ) else {
            errors[attachmentID] = VoiceTranscriptionError(
                message: "Audio file is unavailable.",
                action: nil
            )
            return
        }

        let candidates = Self.candidateRecognizers()
        guard !candidates.isEmpty else {
            errors[attachmentID] = VoiceTranscriptionError(
                message: "Enable Dictation & offline languages in System Settings.",
                action: .openDictationSettings
            )
            return
        }

        var bestResult: (transcript: VoiceTranscript, score: Double)?
        var lastError: NSError?

        for entry in candidates {
            let outcome = await Self.recognize(
                url: playableURL,
                recognizer: entry.recognizer,
                requireOnDevice: entry.onDevice
            )
            switch outcome {
            case .success(let rec):
                if let currentBest = bestResult {
                    if rec.score > currentBest.score {
                        bestResult = (rec.transcript, rec.score)
                    }
                } else {
                    bestResult = (rec.transcript, rec.score)
                }

                // Early exit when first candidate is confident and language aligns cleanly
                if rec.confidence >= 0.72 && rec.languageMatches {
                    break
                }
            case .failure(let nsErr):
                lastError = nsErr
            }
            if bestResult != nil, let rec = try? outcome.get(), rec.confidence >= 0.72 && rec.languageMatches {
                break
            }
        }

        guard let winner = bestResult else {
            if let lastError, Self.isMissingOfflineDictationError(lastError) {
                errors[attachmentID] = VoiceTranscriptionError(
                    message: "Enable Dictation & offline languages in System Settings.",
                    action: .openDictationSettings
                )
            } else {
                errors[attachmentID] = VoiceTranscriptionError(
                    message: "Could not recognize speech (enable Dictation & offline languages).",
                    action: .openDictationSettings
                )
            }
            return
        }

        transcripts[attachmentID] = winner.transcript
        saveToDisk()
    }

    public func openSettings(for action: VoiceTranscriptionAction) {
        #if os(macOS)
        let primaryURLString: String
        let fallbackURLString: String
        switch action {
        case .openDictationSettings:
            primaryURLString = "x-apple.systempreferences:com.apple.Keyboard-Settings.extension"
            fallbackURLString = "x-apple.systempreferences:com.apple.preference.keyboard?Dictation"
        case .openSpeechPrivacySettings:
            primaryURLString = "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition"
            fallbackURLString = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_SpeechRecognition"
        }
        if let url = URL(string: primaryURLString), NSWorkspace.shared.open(url) {
            return
        }
        if let fallback = URL(string: fallbackURLString) {
            NSWorkspace.shared.open(fallback)
        }
        #else
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
        #endif
    }

    // MARK: - Authorization & Locale Selection

    private func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current != .notDetermined {
            return current
        }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    private func authorizationError(for status: SFSpeechRecognizerAuthorizationStatus) -> VoiceTranscriptionError {
        switch status {
        case .denied:
            return VoiceTranscriptionError(
                message: "Speech recognition permission is disabled.",
                action: .openSpeechPrivacySettings
            )
        case .restricted:
            return VoiceTranscriptionError(
                message: "Speech recognition is restricted on this device.",
                action: .openSpeechPrivacySettings
            )
        case .notDetermined:
            return VoiceTranscriptionError(
                message: "Speech recognition permission required.",
                action: .openSpeechPrivacySettings
            )
        case .authorized:
            return VoiceTranscriptionError(message: "", action: nil)
        @unknown default:
            return VoiceTranscriptionError(
                message: "Speech recognition unavailable.",
                action: .openSpeechPrivacySettings
            )
        }
    }

    private nonisolated static func isMissingOfflineDictationError(_ error: NSError) -> Bool {
        if error.domain == "kAFAssistantErrorDomain" && [1101, 1107, 203].contains(error.code) {
            return true
        }
        let desc = error.localizedDescription.lowercased()
        return desc.contains("local speech recognition") || desc.contains("siri") || desc.contains("dictation")
    }

    private nonisolated static func candidateRecognizers() -> [(recognizer: SFSpeechRecognizer, onDevice: Bool)] {
        let supported = SFSpeechRecognizer.supportedLocales()
        var preferredIdentifiers: [String] = []
        for lang in Locale.preferredLanguages {
            preferredIdentifiers.append(lang)
        }
        for fallback in ["ru-RU", "en-US", "tr-TR", "uk-UA"] {
            preferredIdentifiers.append(fallback)
        }

        var seenLocaleIDs = Set<String>()
        var resolvedLocales: [Locale] = []

        for raw in preferredIdentifiers {
            let requested = Locale(identifier: raw)
            let langCode = requested.language.languageCode?.identifier.lowercased() ?? raw.lowercased()

            let match: Locale? =
                supported.first(where: { $0.identifier.caseInsensitiveCompare(raw) == .orderedSame })
                ?? supported.first(where: { $0.language.languageCode?.identifier.lowercased() == langCode })

            if let match, seenLocaleIDs.insert(match.identifier).inserted {
                resolvedLocales.append(match)
            }
            if resolvedLocales.count >= 4 {
                break
            }
        }

        let built: [(recognizer: SFSpeechRecognizer, onDevice: Bool)] = resolvedLocales.compactMap { locale in
            guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
                return nil
            }
            return (recognizer, recognizer.supportsOnDeviceRecognition)
        }

        let onDeviceOnly = built.filter { $0.onDevice }
        return onDeviceOnly.isEmpty ? built : onDeviceOnly
    }

    // MARK: - Recognition & Scoring

    private struct RecognitionOutcome: Sendable {
        let transcript: VoiceTranscript
        let confidence: Double
        let languageMatches: Bool
        let score: Double
    }

    private nonisolated static func recognize(
        url: URL,
        recognizer: SFSpeechRecognizer,
        requireOnDevice: Bool
    ) async -> Result<RecognitionOutcome, NSError> {
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        request.addsPunctuation = true
        request.requiresOnDeviceRecognition = requireOnDevice

        let localeLang = (recognizer.locale.language.languageCode?.identifier ?? recognizer.locale.identifier)
            .prefix(2)
            .lowercased()

        let raw: Result<(text: String, confidence: Double), NSError> = await withCheckedContinuation { continuation in
            let lock = NSLock()
            var finished = false
            var taskRef: SFSpeechRecognitionTask?

            func complete(with value: Result<(text: String, confidence: Double), NSError>) {
                lock.lock()
                guard !finished else {
                    lock.unlock()
                    return
                }
                finished = true
                let task = taskRef
                lock.unlock()
                task?.cancel()
                continuation.resume(returning: value)
            }

            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    let text = result.bestTranscription.formattedString
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let segments = result.bestTranscription.segments
                    let avgConf: Double
                    if segments.isEmpty {
                        avgConf = text.isEmpty ? 0 : 0.45
                    } else {
                        let sum = segments.reduce(0.0) { $0 + Double($1.confidence) }
                        avgConf = sum / Double(segments.count)
                    }
                    if text.isEmpty {
                        complete(with: .failure(NSError(domain: "MultumVoiceTranscription", code: -1)))
                    } else {
                        complete(with: .success((text, avgConf)))
                    }
                } else if let error {
                    complete(with: .failure(error as NSError))
                }
            }

            lock.lock()
            taskRef = task
            lock.unlock()
        }

        switch raw {
        case .failure(let err):
            return .failure(err)
        case .success(let payload):
            let nlRecognizer = NLLanguageRecognizer()
            nlRecognizer.processString(payload.text)
            let dominantNL = nlRecognizer.dominantLanguage?.rawValue.prefix(2).lowercased()
            let languageMatches = dominantNL == localeLang
            let resolvedLang = (dominantNL ?? localeLang).uppercased()

            let lengthBonus = min(0.15, Double(payload.text.count) * 0.003)
            let alignmentBonus = languageMatches ? 0.35 : 0.0
            let totalScore = payload.confidence + alignmentBonus + lengthBonus

            return .success(RecognitionOutcome(
                transcript: VoiceTranscript(text: payload.text, languageCode: resolvedLang),
                confidence: payload.confidence,
                languageMatches: languageMatches,
                score: totalScore
            ))
        }
    }

    // MARK: - Persistence

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: storeURL),
              let decoded = try? JSONDecoder().decode([String: VoiceTranscript].self, from: data)
        else {
            return
        }
        var mapped: [UUID: VoiceTranscript] = [:]
        for (key, value) in decoded {
            if let uuid = UUID(uuidString: key) {
                mapped[uuid] = value
            }
        }
        self.transcripts = mapped
    }

    private func saveToDisk() {
        var encoded: [String: VoiceTranscript] = [:]
        for (key, value) in transcripts {
            encoded[key.uuidString] = value
        }
        guard let data = try? JSONEncoder().encode(encoded) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }
}
