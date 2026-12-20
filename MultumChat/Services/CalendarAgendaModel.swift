import Foundation
import Observation
import MultumCore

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

    private(set) var events: [CalendarEvent] = []
    private(set) var issues: [SourceIssue] = []
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    private(set) var hasSources = false
    private var lastRefresh: Date?
    private var loadedDay: Date?
    private var loadedSourceIDs = Set<UUID>()

    func load(accounts: [Account], registry: ProviderRegistry, keychain: KeychainStore, store: SQLiteStore, force: Bool) async {
        guard !isLoading else { return }
        let day = Calendar.current.startOfDay(for: Date())
        let interval = DateInterval(start: day, end: Calendar.current.date(byAdding: .day, value: 30, to: day)!)
        let sources = accounts.filter { !$0.isDemo && registry.provider(for: $0.providerID) is any CalendarEventProviding }
        hasSources = !sources.isEmpty
        let sourceIDs = Set(sources.map(\.id))
        if !force, issues.isEmpty, loadedDay == day, loadedSourceIDs == sourceIDs,
           let lastRefresh, Date().timeIntervalSince(lastRefresh) < 60 { return }
        isLoading = true
        defer { isLoading = false }
        events = ((try? await store.fetchCalendarEvents(interval: interval)) ?? []).filter { sourceIDs.contains($0.accountID) }
        issues = []
        await withTaskGroup(of: SourceResult.self) { group in
            for account in sources {
                guard let provider = registry.provider(for: account.providerID) as? any CalendarEventProviding else { continue }
                let credentials = keychain.load(for: account.id)
                group.addTask {
                    do {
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
                } else {
                    let provider = registry.descriptor(for: result.account.providerID)?.displayName ?? result.account.providerID.rawValue
                    issues.append(SourceIssue(id: result.account.id,
                                              accountLabel: "\(provider) · \(result.account.displayName)",
                                              message: result.error ?? ""))
                }
                events.sort { $0.start == $1.start ? $0.id < $1.id : $0.start < $1.start }
            }
        }
        if !Task.isCancelled { lastRefresh = Date(); loadedDay = day; loadedSourceIDs = sourceIDs; hasLoaded = true }
    }
}
