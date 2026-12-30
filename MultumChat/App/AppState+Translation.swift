import Foundation
import NaturalLanguage
import SwiftUI
import Translation
import MultumCore

/// Supported target language descriptor for on-device Apple Translation.
public struct TranslationLanguageOption: Identifiable, Hashable, Sendable {
    public let code: String
    public var id: String { code }

    public var localizedName: String {
        Locale.current.localizedString(forLanguageCode: code)?.capitalized ?? code.uppercased()
    }
}

/// Manages language detection, supported language lists, and Apple `Translation` framework sessions.
@MainActor
public enum MessageTranslationHelper {
    /// Common languages supported by Apple's on-device Translation framework.
    public static let supportedLanguages: [TranslationLanguageOption] = [
        "en", "ru", "es", "fr", "de", "it", "pt", "pl", "uk", "tr",
        "ar", "zh-Hans", "zh-Hant", "ja", "ko", "nl", "vi", "id", "th", "hi"
    ].map { TranslationLanguageOption(code: $0) }

    /// Defaults to Multum's current interface language (falls back to `"en"`).
    public static var defaultTargetLanguageCode: String {
        if let appLang = UserDefaults.standard.string(forKey: "appLanguage"),
           !appLang.isEmpty, appLang != "system" {
            return appLang
        }
        return Locale.preferredLanguages.first.flatMap { code in
            let locale = Locale(identifier: code)
            return locale.language.languageCode?.identifier
        } ?? "en"
    }

    /// Detects the dominant language of `text` using Apple's `NLLanguageRecognizer`.
    public static func detectLanguageCode(for text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)
        guard let dominant = recognizer.dominantLanguage, dominant != .undetermined else {
            return nil
        }
        return dominant.rawValue
    }

    /// Returns true if `sourceCode` and `targetCode` refer to the same base language.
    public static func isSameLanguage(_ sourceCode: String?, _ targetCode: String) -> Bool {
        guard let sourceCode, !sourceCode.isEmpty else { return false }
        let s = sourceCode.lowercased().split(separator: "-").first.map(String.init) ?? sourceCode.lowercased()
        let t = targetCode.lowercased().split(separator: "-").first.map(String.init) ?? targetCode.lowercased()
        return s == t
    }
}

/// Request envelope processed by `.translationTask(configuration)` inside SwiftUI views.
struct TranslationWorkRequest: Identifiable, Sendable {
    let id = UUID()
    let messageID: UUID
    let text: String
    let sourceCode: String?
    let targetCode: String
}

/// AppState helpers for persisting cached translations and reading per-chat auto-translation settings.
@MainActor
extension AppState {
    /// Saves a translated message body into SQLite and updates the in-memory `messages` array.
    public func saveMessageTranslation(messageID: UUID, translatedBody: String, language: String, sourceBody: String? = nil) async {
        guard let store else { return }
        if let sourceBody, let message = messages.first(where: { $0.id == messageID }), message.body != sourceBody { return }
        do { try await store.updateMessageTranslation(
            id: messageID,
            translatedBody: translatedBody,
            translatedLanguage: language,
            expectedBody: sourceBody
        ) } catch {
            lastSyncBanner = "Could not save translation: \(error.localizedDescription)"
            return
        }
        if let idx = messages.firstIndex(where: { $0.id == messageID }),
           sourceBody == nil || messages[idx].body == sourceBody {
            messages[idx] = messages[idx].updatingTranslation(translatedBody, language: language)
        }
    }

    /// Returns the `autoTranslateLanguage` configured for `conversationID`, if any.
    public func autoTranslateLanguage(for conversationID: UUID) -> String? {
        conversations.first(where: { $0.id == conversationID })?.autoTranslateLanguage
    }
}

struct ChatTranslationFailure: Equatable {
    let sourceCode: String
    let targetCode: String
    let message: String
}

/// Owns one translation at a time using the chat's single, persisted language pair.
struct ChatAutoTranslationWorker: View {
    @Environment(AppState.self) private var appState
    let conversationID: UUID
    let targetLanguage: String?
    let retryToken: UUID
    @Binding var errorMessage: ChatTranslationFailure?
    @State private var configuration: TranslationSession.Configuration?
    @State private var request: TranslationWorkRequest?
    @State private var attempted: Set<MessageTranslationIdentity> = []
    @State private var sourceLanguage: String?

    private var inputs: [MessageTranslationIdentity] {
        guard let targetLanguage, !targetLanguage.isEmpty else { return [] }
        return appState.messages.filter { $0.conversationID == conversationID }
            .filter { MessageTranslationPolicy.needsTranslation($0, targetLanguage: targetLanguage) }
            .map { MessageTranslationIdentity(message: $0, targetLanguage: targetLanguage) }
    }

    var body: some View {
        Color.clear.frame(width: 1, height: 1).accessibilityHidden(true)
            .onChange(of: inputs, initial: true) { _, _ in scheduleNext() }
            .onChange(of: targetLanguage) { _, _ in restart() }
            .onChange(of: retryToken) { _, _ in restart() }
            .translationTask(configuration) { session in
                guard let current = request,
                      MessageTranslationHelper.isSameLanguage(session.sourceLanguage?.languageCode?.identifier, current.sourceCode ?? ""),
                      MessageTranslationHelper.isSameLanguage(session.targetLanguage?.languageCode?.identifier, current.targetCode) else { return }
                do {
                    let availability = await LanguageAvailability().status(
                        from: Locale.Language(identifier: current.sourceCode ?? ""),
                        to: Locale.Language(identifier: current.targetCode))
                    try Task.checkCancellation()
                    guard request?.id == current.id else { return }
                    guard availability == .installed else {
                        throw NSError(domain: "MultumTranslation", code: 1, userInfo: [NSLocalizedDescriptionKey:
                            "\((current.sourceCode ?? "").uppercased()) → \(current.targetCode.uppercased()): "
                            + L("Download the selected language dictionaries in auto-translate settings.")])
                    }
                    let translatedBody: String
                    if EmailHTMLBodyView.looksLikeHTML(current.text) {
                        translatedBody = try await HTMLTranslator.translateHTML(current.text, using: session)
                    } else {
                        let response = try await session.translate(current.text)
                        guard MessageTranslationHelper.isSameLanguage(response.targetLanguage.languageCode?.identifier, current.targetCode),
                              !response.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            throw TranslationError.internalError
                        }
                        translatedBody = response.targetText
                    }
                    if let message = appState.messages.first(where: { $0.id == current.messageID }),
                       let subject = message.subject?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !subject.isEmpty {
                        if let subjResp = try? await session.translate(subject),
                           !subjResp.targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            let key = "multum.translation.subject.\(current.messageID.uuidString).\(current.targetCode)"
                            UserDefaults.standard.set(subjResp.targetText, forKey: key)
                        }
                    }
                    try Task.checkCancellation()
                    guard request?.id == current.id,
                          appState.autoTranslateLanguage(for: conversationID) == current.targetCode else { return }
                    guard !translatedBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw TranslationError.internalError
                    }
                    await appState.saveMessageTranslation(messageID: current.messageID,
                        translatedBody: translatedBody, language: current.targetCode, sourceBody: current.text)
                } catch is CancellationError {
                    // Stop, language changes and leaving the chat cancel the current job.
                } catch {
                    if !Task.isCancelled && request?.id == current.id {
                        errorMessage = ChatTranslationFailure(sourceCode: current.sourceCode ?? "",
                            targetCode: current.targetCode, message: error.localizedDescription)
                    }
                }
                guard request?.id == current.id else { return }
                request = nil
                scheduleNext()
            }
    }

    private func restart() {
        request = nil
        sourceLanguage = nil
        attempted.removeAll()
        errorMessage = nil
        scheduleNext()
    }

    private func scheduleNext() {
        guard let targetLanguage, !targetLanguage.isEmpty else {
            configuration = nil
            request = nil
            attempted.removeAll()
            return
        }
        if let request {
            if inputs.contains(where: { $0.messageID == request.messageID && $0.sourceBody == request.text && $0.targetLanguage == request.targetCode }) { return }
            self.request = nil
        }
        let pending = appState.messages.filter { $0.conversationID == conversationID }
            .sorted { $0.timestamp > $1.timestamp }
        if sourceLanguage == nil {
            let key = "multum.translation.source.\(conversationID.uuidString)"
            let sample = pending.prefix(30).map(\.body).joined(separator: " ")
            sourceLanguage = MessageTranslationPolicy.chatSourceLanguage(
                stored: UserDefaults.standard.string(forKey: key),
                detectedFromChat: MessageTranslationHelper.detectLanguageCode(for: sample))
            if let sourceLanguage { UserDefaults.standard.set(sourceLanguage, forKey: key) }
        }
        guard let source = sourceLanguage,
              !MessageTranslationHelper.isSameLanguage(source, targetLanguage) else { return }
        for message in pending {
            let identity = MessageTranslationIdentity(message: message, targetLanguage: targetLanguage)
            guard MessageTranslationPolicy.needsTranslation(message, targetLanguage: targetLanguage),
                  attempted.insert(identity).inserted else { continue }
            request = TranslationWorkRequest(messageID: message.id, text: message.body, sourceCode: source, targetCode: targetLanguage)
            if var config = configuration {
                config.source = Locale.Language(identifier: source)
                config.target = Locale.Language(identifier: targetLanguage)
                config.invalidate()
                configuration = config
            } else {
                configuration = TranslationSession.Configuration(source: Locale.Language(identifier: source), target: Locale.Language(identifier: targetLanguage))
            }
            return
        }
    }
}

/// Custom translation window powered by Apple's on-device `TranslationSession`.
/// Includes a Copy icon button and the per-chat "Auto translate messages" checkbox to its right.
struct MessageTranslationSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let message: Message

    @State private var targetLanguage: String = MessageTranslationHelper.defaultTargetLanguageCode
    @State private var translatedText: String = ""
    @State private var isTranslating = false
    @State private var errorMessage: String?
    @State private var didCopy = false
    @State private var autoTranslateEnabled = false
    @State private var showClassicTranslation = false
    @State private var translationConfig: TranslationSession.Configuration?

    private var conversation: Conversation? {
        appState.conversations.first(where: { $0.id == message.conversationID })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(L("Translate"))
                    .font(.headline)
                Spacer()
                Picker(L("Target language"), selection: $targetLanguage) {
                    ForEach(MessageTranslationHelper.supportedLanguages) { option in
                        Text(option.localizedName).tag(option.code)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 160)
                .onChange(of: targetLanguage) { _, newLang in
                    if autoTranslateEnabled, let conv = conversation {
                        Task { await appState.setAutoTranslateLanguage(newLang, for: conv) }
                        triggerTranslation(to: newLang)
                    }
                }
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(message.body)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Divider()

                    if isTranslating {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(L("Translating…"))
                                .font(.body)
                                .foregroundStyle(.secondary)
                        }
                    } else if let errorMessage {
                        Text(errorMessage)
                            .font(.callout)
                            .foregroundStyle(.red)
                    } else if !translatedText.isEmpty {
                        Text(translatedText)
                            .font(.body)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Button(L("Translate")) {
                            if autoTranslateEnabled {
                                triggerTranslation(to: targetLanguage)
                            } else {
                                showClassicTranslation = true
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
            .frame(minHeight: 100, maxHeight: 260)

            Divider()

            HStack(spacing: 12) {
                Button {
                    let textToCopy = translatedText.isEmpty ? message.body : translatedText
                    #if os(macOS)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(textToCopy, forType: .string)
                    #else
                    UIPasteboard.general.string = textToCopy
                    #endif
                    didCopy = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        didCopy = false
                    }
                } label: {
                    Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .help(L("Copy translation"))
                .accessibilityLabel(L("Copy translation"))

                Toggle(L("Auto translate messages"), isOn: $autoTranslateEnabled)
                    #if os(macOS)
                    .toggleStyle(.checkbox)
                    #endif
                    .onChange(of: autoTranslateEnabled) { _, enabled in
                        guard let conv = conversation else { return }
                        let target = enabled ? targetLanguage : nil
                        Task { await appState.setAutoTranslateLanguage(target, for: conv) }
                        if enabled && translatedText.isEmpty {
                            triggerTranslation(to: targetLanguage)
                        }
                    }

                Spacer(minLength: 0)

                Button(L("Cancel")) {
                    translationConfig = nil
                    isTranslating = false
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(L("Start")) {
                    Task {
                        if autoTranslateEnabled, let conv = conversation {
                            await appState.setAutoTranslateLanguage(targetLanguage, for: conv)
                        }
                        if autoTranslateEnabled, !translatedText.isEmpty, translatedText != message.body {
                            await appState.saveMessageTranslation(
                                messageID: message.id,
                                translatedBody: translatedText,
                                language: targetLanguage
                            )
                        }
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isTranslating)
            }
        }
        .padding(16)
        .frame(minWidth: 360, idealWidth: 420)
        .translationPresentation(isPresented: $showClassicTranslation, text: message.body)
        .onAppear {
            if let existingLang = conversation?.autoTranslateLanguage, !existingLang.isEmpty {
                autoTranslateEnabled = true
                targetLanguage = existingLang
            } else {
                autoTranslateEnabled = false
                targetLanguage = MessageTranslationHelper.defaultTargetLanguageCode
            }
            if let cached = message.translatedBody, !cached.isEmpty,
               message.translatedLanguage == targetLanguage {
                translatedText = cached
            } else if autoTranslateEnabled {
                triggerTranslation(to: targetLanguage)
            }
        }
        .translationTask(translationConfig) { session in
            isTranslating = true
            errorMessage = nil
            do {
                let response = try await session.translate(message.body)
                translatedText = response.targetText
            } catch is CancellationError {
                errorMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
            isTranslating = false
        }
    }

    private func triggerTranslation(to targetCode: String) {
        let sourceCode = MessageTranslationHelper.detectLanguageCode(for: message.body)
        let sourceLang = sourceCode.map { Locale.Language(identifier: $0) }
        let targetLang = Locale.Language(identifier: targetCode)
        isTranslating = true
        errorMessage = nil
        if var config = translationConfig {
            config.source = sourceLang
            config.target = targetLang
            config.invalidate()
            translationConfig = config
        } else {
            translationConfig = TranslationSession.Configuration(source: sourceLang, target: targetLang)
        }
    }
}

/// Dedicated per-chat auto-translation settings sheet with source/target language pickers
/// and Apple's on-device dictionary download trigger (`prepareTranslation()`).
struct ChatAutoTranslateSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let conversation: Conversation
    var translationError: ChatTranslationFailure? = nil
    var onStart: (() -> Void)? = nil

    @State private var sourceLanguage: String = "en"
    @State private var targetLanguage: String = MessageTranslationHelper.defaultTargetLanguageCode
    @State private var initialSourceLanguage: String = "en"
    @State private var initialTargetLanguage: String = MessageTranslationHelper.defaultTargetLanguageCode
    @State private var isPreparing = false
    @State private var pairStatus: LanguageAvailability.Status?
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var translationConfig: TranslationSession.Configuration?

    private var isEnabled: Bool {
        conversation.autoTranslateLanguage?.isEmpty == false
    }

    private var hasChanges: Bool {
        sourceLanguage != initialSourceLanguage || targetLanguage != initialTargetLanguage
    }

    private var canStart: Bool {
        !isPreparing && pairStatus == .installed && effectiveSourceLanguage != targetLanguage
    }

    private var canDownload: Bool {
        !isPreparing && pairStatus == .supported
    }

    private var effectiveSourceLanguage: String? { sourceLanguage }

    private var currentPairError: String? {
        guard let translationError, translationError.sourceCode == sourceLanguage,
              translationError.targetCode == targetLanguage else { return nil }
        return translationError.message
    }

    var body: some View {
        VStack(spacing: 0) {
            PopupHeaderView(title: L("Auto-translate")) {
                translationConfig = nil
                isPreparing = false
                dismiss()
            }
            Divider()

            VStack(alignment: .leading, spacing: 14) {
                Form {
                Picker(L("From"), selection: $sourceLanguage) {
                    ForEach(MessageTranslationHelper.supportedLanguages) { option in
                        Text(option.localizedName).tag(option.code)
                    }
                }
                .onChange(of: sourceLanguage) { _, _ in
                    Task { await checkAvailability() }
                }
                Picker(L("To"), selection: $targetLanguage) {
                    ForEach(MessageTranslationHelper.supportedLanguages) { option in
                        Text(option.localizedName).tag(option.code)
                    }
                }
                .onChange(of: targetLanguage) { _, _ in
                    Task { await checkAvailability() }
                }
            }
            .formStyle(.grouped)
            .fixedSize(horizontal: false, vertical: true)

            if isPreparing {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(L("Downloading language dictionaries…"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else if let errorMessage = errorMessage ?? currentPairError {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
            } else if let pairStatus {
                switch pairStatus {
                case .installed:
                    Label(L("Languages downloaded and ready"), systemImage: "checkmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.green)
                case .supported:
                    Label(L("Download required for this language pair"), systemImage: "arrow.down.circle")
                        .font(.callout)
                        .foregroundStyle(.orange)
                case .unsupported:
                    Label(L("Language pair is not supported on device"), systemImage: "xmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                @unknown default:
                    EmptyView()
                }
            }

            HStack(spacing: 10) {
                Spacer(minLength: 0)

                Button(L("Download")) {
                    prepareDictionaries()
                }
                .disabled(!canDownload)

                if isEnabled {
                    Button(L("Stop"), role: .destructive) {
                        Task {
                            await appState.setAutoTranslateLanguage(nil, for: conversation)
                            dismiss()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                }
                if !isEnabled || hasChanges {
                    Button(L(isEnabled ? "Apply" : "Start")) {
                        Task {
                            UserDefaults.standard.set(sourceLanguage, forKey: "multum.translation.source.\(conversation.id.uuidString)")
                            await appState.setAutoTranslateLanguage(targetLanguage, for: conversation)
                            onStart?()
                            dismiss()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canStart)
                }
            }
            }
            .padding(16)
        }
        .frame(minWidth: 260, idealWidth: 290)
        .onAppear {
            if let existing = conversation.autoTranslateLanguage, !existing.isEmpty {
                targetLanguage = existing
            } else {
                targetLanguage = MessageTranslationHelper.defaultTargetLanguageCode
            }
            let sample = appState.messages.filter { $0.conversationID == conversation.id }
                .sorted { $0.timestamp > $1.timestamp }.prefix(30).map(\.body).joined(separator: " ")
            if let resolved = MessageTranslationPolicy.chatSourceLanguage(
                stored: UserDefaults.standard.string(forKey: "multum.translation.source.\(conversation.id.uuidString)"),
                detectedFromChat: MessageTranslationHelper.detectLanguageCode(for: sample)) {
                sourceLanguage = resolved
            }
            initialSourceLanguage = sourceLanguage
            initialTargetLanguage = targetLanguage
            Task { await checkAvailability() }
        }
        .translationTask(translationConfig) { session in
            isPreparing = true
            statusMessage = nil
            errorMessage = nil
            do {
                try await session.prepareTranslation()
                await checkAvailability()
            } catch is CancellationError {
                statusMessage = nil
            } catch {
                errorMessage = error.localizedDescription
            }
            isPreparing = false
        }
    }

    private func checkAvailability() async {
        errorMessage = nil
        pairStatus = nil
        let selection = (sourceLanguage, targetLanguage)
        let target = Locale.Language(identifier: targetLanguage)
        let availability = LanguageAvailability()
        guard let sourceCode = effectiveSourceLanguage else {
            errorMessage = L("Choose a source language to download its dictionaries.")
            return
        }
        let source = Locale.Language(identifier: sourceCode)
        let status = await availability.status(from: source, to: target)
        guard selection.0 == sourceLanguage && selection.1 == targetLanguage else { return }
        pairStatus = status
    }

    private func prepareDictionaries() {
        guard let sourceCode = effectiveSourceLanguage else { return }
        let sourceLang = Locale.Language(identifier: sourceCode)
        let targetLang = Locale.Language(identifier: targetLanguage)
        isPreparing = true
        statusMessage = nil
        errorMessage = nil
        if var config = translationConfig {
            config.source = sourceLang
            config.target = targetLang
            config.invalidate()
            translationConfig = config
        } else {
            translationConfig = TranslationSession.Configuration(source: sourceLang, target: targetLang)
        }
    }
}

/// Translates only visible text nodes inside an HTML email while preserving tags,
/// styles, scripts, comments, images, and layout verbatim.
enum HTMLTranslator {
    private static let rawBlockRegex = try? NSRegularExpression(
        pattern: "<!--[\\s\\S]*?-->|<head\\b[^>]*>[\\s\\S]*?</head>|<style\\b[^>]*>[\\s\\S]*?</style>|<script\\b[^>]*>[\\s\\S]*?</script>|<[^>]+>",
        options: [.caseInsensitive]
    )

    static func translateHTML(_ html: String, using session: TranslationSession) async throws -> String {
        guard let regex = rawBlockRegex else { return html }
        let ns = html as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        let matches = regex.matches(in: html, options: [], range: fullRange)

        var segments: [String] = []
        var translatableIndices: [Int] = []
        var leadingSpaces: [Int: String] = [:]
        var trailingSpaces: [Int: String] = [:]
        var requests: [TranslationSession.Request] = []

        var cursor = 0
        for match in matches {
            if match.range.location > cursor {
                let textRange = NSRange(location: cursor, length: match.range.location - cursor)
                let rawText = ns.substring(with: textRange)
                let idx = segments.count
                segments.append(rawText)
                if let prepared = prepareTextNode(rawText) {
                    translatableIndices.append(idx)
                    leadingSpaces[idx] = prepared.leading
                    trailingSpaces[idx] = prepared.trailing
                    requests.append(TranslationSession.Request(
                        sourceText: prepared.core,
                        clientIdentifier: String(idx)
                    ))
                }
            }
            segments.append(ns.substring(with: match.range))
            cursor = match.range.location + match.range.length
        }

        if cursor < ns.length {
            let tailRange = NSRange(location: cursor, length: ns.length - cursor)
            let rawText = ns.substring(with: tailRange)
            let idx = segments.count
            segments.append(rawText)
            if let prepared = prepareTextNode(rawText) {
                translatableIndices.append(idx)
                leadingSpaces[idx] = prepared.leading
                trailingSpaces[idx] = prepared.trailing
                requests.append(TranslationSession.Request(
                    sourceText: prepared.core,
                    clientIdentifier: String(idx)
                ))
            }
        }

        guard !requests.isEmpty else { return html }

        let responses = try await session.translations(from: requests)
        for response in responses {
            guard let idStr = response.clientIdentifier,
                  let idx = Int(idStr),
                  idx < segments.count else { continue }
            let escaped = escapeHTML(response.targetText)
            let leading = leadingSpaces[idx] ?? ""
            let trailing = trailingSpaces[idx] ?? ""
            segments[idx] = leading + escaped + trailing
        }

        return segments.joined()
    }

    private static func prepareTextNode(_ raw: String) -> (leading: String, core: String, trailing: String)? {
        let decoded = decodeBasicEntities(raw)
        let leadingEnd = decoded.firstIndex(where: { !$0.isWhitespace }) ?? decoded.endIndex
        let leading = String(decoded[..<leadingEnd])
        guard leadingEnd < decoded.endIndex else { return nil }

        let trailingStart = decoded.lastIndex(where: { !$0.isWhitespace }).map { decoded.index(after: $0) } ?? decoded.endIndex
        let trailing = String(decoded[trailingStart...])
        let core = String(decoded[leadingEnd..<trailingStart])

        // Skip nodes without letters (e.g. punctuation, prices, padding).
        guard core.unicodeScalars.contains(where: { CharacterSet.letters.contains($0) }) else {
            return nil
        }
        return (leading, core, trailing)
    }

    private static func decodeBasicEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = text
        let entities: [(String, String)] = [
            ("&nbsp;", " "), ("&zwnj;", ""), ("&zwj;", ""), ("&shy;", ""),
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"),
            ("&#8199;", " "), ("&#65279;", ""), ("&#xa0;", " "), ("&#160;", " ")
        ]
        for (entity, replacement) in entities {
            out = out.replacingOccurrences(of: entity, with: replacement, options: .caseInsensitive)
        }
        return out
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
