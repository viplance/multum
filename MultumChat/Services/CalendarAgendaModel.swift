import Foundation
import Observation
import OSLog
import MultumCore

private let calendarAgendaLogger = Logger(subsystem: "enotix.MultumChat", category: "CalendarAgenda")

@MainActor
@Observable
final class CalendarAgendaModel {
    struct SourceIssue: Identifiable {
        let id: UUID
        let accountLabel: String
        let message: String
    }
    private struct SourceResult: Sendable {
        let account: Account
        let events: [CalendarEvent]?
        let error: String?
    }

    static func formattedAccountLabel(provider: String, account: Account) -> String {
        let trimmedDisplay = account.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedIdentifier = account.accountIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail: String
        if !trimmedDisplay.isEmpty && trimmedDisplay.caseInsensitiveCompare(provider) != .orderedSame {
            detail = trimmedDisplay
        } else if !trimmedIdentifier.isEmpty && trimmedIdentifier.caseInsensitiveCompare(provider) != .orderedSame {
            detail = trimmedIdentifier
        } else {
            return provider
        }
        return "\(provider) · \(detail)"
    }

    private(set) var events: [CalendarEvent] = []
    private(set) var issues: [SourceIssue] = []
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    private(set) var hasSources = false

    func removeEvents(for accountID: UUID) {
        events.removeAll { $0.accountID == accountID }
        issues.removeAll { $0.id == accountID }
    }

    func load(accounts: [Account], registry: ProviderRegistry, keychain: KeychainStore, store: SQLiteStore, cacheReader: SQLiteStore, force: Bool) async {
        guard !isLoading else { return }
        let day = Calendar.current.startOfDay(for: Date())
        let interval = DateInterval(start: day, end: Calendar.current.date(byAdding: .day, value: 30, to: day)!)
        let sources = accounts.filter { $0.isActive && !$0.isDemo && registry.provider(for: $0.providerID) is any CalendarEventProviding }
        hasSources = !sources.isEmpty
        let sourceIDs = Set(sources.map(\.id))
        isLoading = true
        defer { isLoading = false }
        // Display the durable snapshot before waiting for credentials or the network.
        if let cached = try? await cacheReader.fetchCalendarEvents(interval: interval) {
            events = cached.filter { sourceIDs.contains($0.accountID) }
        } else {
            events = events.filter { sourceIDs.contains($0.accountID) && $0.start < interval.end && $0.end >= interval.start }
        }
        hasLoaded = true
        issues = []
        await withTaskGroup(of: SourceResult.self) { group in
            for account in sources {
                guard let provider = registry.provider(for: account.providerID) as? any CalendarEventProviding else { continue }
                group.addTask {
                    do {
                        if !force, try await cacheReader.calendarCacheIsFresh(accountID: account.id, interval: interval) {
                            return SourceResult(account: account, events: nil, error: nil)
                        }
                        try Task.checkCancellation()
                        let credentials = keychain.load(for: account.id)
                        let events = try await provider.calendarEvents(account: account, credentials: credentials, interval: interval)
                        try Task.checkCancellation()
                        try await store.replaceCalendarEvents(accountID: account.id, interval: interval, events: events)
                        return SourceResult(account: account, events: events, error: nil)
                    } catch {
                        return SourceResult(account: account, events: nil, error: error.localizedDescription)
                    }
                }
            }
            for await result in group {
                guard !Task.isCancelled else { continue }
                if let fresh = result.events {
                    events.removeAll { $0.accountID == result.account.id }
                    events += fresh.filter { $0.start < interval.end && $0.end >= interval.start }
                } else if let error = result.error {
                    let provider = registry.descriptor(for: result.account.providerID)?.displayName ?? result.account.providerID.rawValue
                    let label = Self.formattedAccountLabel(provider: provider, account: result.account)
                    calendarAgendaLogger.error("Calendar source issue accountID=\(result.account.id.uuidString, privacy: .public) source=\(label, privacy: .public): \(error, privacy: .public)")
                    issues.append(SourceIssue(id: result.account.id,
                                              accountLabel: label,
                                              message: error))
                }
                events.sort { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
            }
        }
    }
}
