import SwiftUI
import MultumCore

struct CalendarAgendaView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var isHoveringClose = false
    @State private var showRefreshSpinner = false
    @State private var refreshSpinnerShownAt: Date?
    @State private var refreshSpinnerHideTask: Task<Void, Never>?
    @Environment(\.locale) private var locale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedEvent: CalendarEvent?
    @AppStorage(CalendarReminderPresenter.enabledDefaultsKey) private var showReminders = true

    private var days: [Date] {
        Array(groupedEvents.keys).sorted()
    }

    private var groupedEvents: [Date: [CalendarEvent]] {
        let today = Calendar.current.startOfDay(for: Date())
        return Dictionary(grouping: appState.calendarAgenda.events) {
            Calendar.current.startOfDay(for: max(today, $0.start))
        }
    }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            agenda(now: context.date)
        }
        .onAppear {
            updateRefreshSpinner(isLoading: appState.calendarAgenda.isLoading)
        }
        .onChange(of: appState.calendarAgenda.isLoading) { _, isLoading in
            updateRefreshSpinner(isLoading: isLoading)
        }
    }

    private func updateRefreshSpinner(isLoading: Bool) {
        if isLoading {
            refreshSpinnerHideTask?.cancel()
            refreshSpinnerHideTask = nil
            if !showRefreshSpinner {
                showRefreshSpinner = true
                refreshSpinnerShownAt = Date()
            }
        } else if showRefreshSpinner, refreshSpinnerHideTask == nil {
            let cycleDuration: TimeInterval = 2.4
            let elapsed = Date().timeIntervalSince(refreshSpinnerShownAt ?? Date())
            let remainder = elapsed.truncatingRemainder(dividingBy: cycleDuration)
            let delay = max(0, cycleDuration * 0.95 - remainder)
            refreshSpinnerHideTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled else { return }
                if !appState.calendarAgenda.isLoading {
                    showRefreshSpinner = false
                    refreshSpinnerShownAt = nil
                }
                refreshSpinnerHideTask = nil
            }
        }
    }

    private func agenda(now: Date) -> some View {
        let emphasis = CalendarEvent.agendaEmphasis(events: appState.calendarAgenda.events, now: now)
        return NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Button { dismiss() } label: {
                        ZStack {
                            Circle()
                                .fill(Color(red: 1.0, green: 0.37, blue: 0.34))
                                .frame(width: 14, height: 14)
                            Image(systemName: "xmark")
                                .font(.system(size: 7.5, weight: .bold))
                                .foregroundStyle(Color.black.opacity(isHoveringClose ? 0.65 : 0.0))
                        }
                        .contentShape(Rectangle().size(width: 22, height: 22))
                    }
                    .buttonStyle(.plain)
                    .onHover { isHoveringClose = $0 }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel(L("Close"))
                    Text(L("Calendar")).font(.title3.bold())
                    Spacer()
                    if showRefreshSpinner {
                        MultumSpinnerView(height: 12)
                    }
                    Button {
                        Task { await appState.refreshCalendar(force: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .disabled(appState.calendarAgenda.isLoading)
                    .accessibilityLabel(L("Refresh"))
                    Toggle(L("Show reminders"), isOn: $showReminders)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .font(.caption)
                        .onChange(of: showReminders) { _, newValue in
                            if !newValue { CalendarReminderPresenter.shared.dismiss() }
                        }
                    .accessibilityIdentifier("calendarRefreshButton")
                }
                .padding()
                Divider()
                if !appState.calendarAgenda.issues.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(appState.calendarAgenda.issues) { issue in
                            VStack(alignment: .leading, spacing: 2) {
                                Label(issue.accountLabel, systemImage: "exclamationmark.circle")
                                    .font(.caption.bold())
                                Text(localizedIssueMessage(issue.message)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Button(L("Accounts & Settings")) { appState.isSettingsPresented = true }
                            .font(.caption)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(.orange.opacity(0.08))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("calendarSourceIssues")
                }
                if appState.calendarAgenda.events.isEmpty && (!appState.calendarAgenda.hasLoaded || appState.calendarAgenda.isLoading) {
                    MultumSpinnerView(height: 22, showsTrack: true)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("calendarLoadingIndicator")
                } else if appState.calendarAgenda.events.isEmpty {
                    ContentUnavailableView {
                        Label(L(appState.calendarAgenda.issues.isEmpty ? "No upcoming events" : "No events loaded"), systemImage: "calendar")
                    } description: {
                        Text(L(appState.calendarAgenda.hasSources ? "Events for the next 30 days appear here." : "Connect an account with calendar access in Settings."))
                    }
                    .frame(maxHeight: .infinity)
                } else {
                    List {
                        ForEach(days, id: \.self) { day in
                            Section {
                                ForEach(groupedEvents[day] ?? []) { event in
                                    Button { selectedEvent = event } label: {
                                        HStack(alignment: .top, spacing: 12) {
                                            MessengerBadgeView(
                                                descriptor: appState.registry.descriptor(for: event.providerID),
                                                fallbackID: event.providerID,
                                                size: 28
                                            )
                                            .saturation(event.end <= now ? 0 : 1)
                                            .accessibilityElement(children: .ignore)
                                            .accessibilityLabel(appState.registry.descriptor(for: event.providerID)?.displayName ?? event.providerID.rawValue)
                                            .accessibilityIdentifier("calendarEventProviderIcon")
                                            VStack(alignment: .leading, spacing: 4) {
                                                Text(event.title.isEmpty ? L("Untitled event") : event.title)
                                                    .font(.body.weight(.medium))
                                                    .foregroundStyle(.primary)
                                                    .multilineTextAlignment(.leading)
                                                Text(sourceLabel(event))
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                            Spacer(minLength: 0)
                                            Text(event.isAllDay ? L("All day") : event.start.formatted(.dateTime.hour().minute().locale(locale)))
                                                .font(.body.monospacedDigit())
                                                .foregroundStyle(.primary)
                                        }
                                        .padding(.vertical, 4)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .opacity(emphasis[event.id] == .subdued ? 0.65 : 1)
                                    .listRowBackground(eventBackground(emphasis[event.id] ?? .normal))
                                    .accessibilityValue(emphasis[event.id]?.rawValue ?? "normal")
                                    .accessibilityIdentifier("calendarEventRow")
                                }
                            } header: {
                                Text(dayLabel(day))
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(Calendar.current.isDateInToday(day)
                                        ? (colorScheme == .dark ? Color.white : Color.primary)
                                        : Color.secondary)
                                    .textCase(nil)
                                    .padding(.top, 8)
                                    .padding(.bottom, 4)
                                    .accessibilityIdentifier("calendarDayHeader")
                            }
                        }
                    }
                    .listStyle(.plain)
                    .accessibilityIdentifier("calendarEventsList")
                }
            }
            .accessibilityIdentifier("calendarAgenda")
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                repeat {
                    await appState.refreshCalendar()
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                } while !Task.isCancelled
            }
            .sheet(item: $selectedEvent) { event in
                CalendarEventDetailView(event: event, sourceLabel: sourceLabel(event))
            }
        }
    }

    private func eventBackground(_ emphasis: CalendarEventEmphasis) -> Color {
        switch emphasis {
        case .ongoing: return .red.opacity(colorScheme == .dark ? 0.28 : 0.16)
        case .soon: return .yellow.opacity(colorScheme == .dark ? 0.25 : 0.2)
        case .next: return .accentColor.opacity(colorScheme == .dark ? 0.2 : 0.1)
        case .normal, .subdued: return .clear
        }
    }

    private func sourceLabel(_ event: CalendarEvent) -> String {
        let provider = appState.registry.descriptor(for: event.providerID)?.displayName ?? event.providerID.rawValue
        if let account = appState.accounts.first(where: { $0.id == event.accountID }) {
            return CalendarAgendaModel.formattedAccountLabel(provider: provider, account: account)
        }
        return provider
    }

    private func localizedIssueMessage(_ message: String) -> String {
        let authPrefix = "Authentication failed: "
        if message.hasPrefix(authPrefix) {
            let reason = String(message.dropFirst(authPrefix.count))
            let localizedReason = localizedCalendarReason(reason)
            return "\(L("Authentication failed")): \(localizedReason)"
        }
        return localizedCalendarReason(message)
    }

    private func localizedCalendarReason(_ reason: String) -> String {
        let prefix = "Re-sign in to "
        let suffix = " in Settings to load calendar events."
        if reason.hasPrefix(prefix), reason.hasSuffix(suffix) {
            let start = reason.index(reason.startIndex, offsetBy: prefix.count)
            let end = reason.index(reason.endIndex, offsetBy: -suffix.count)
            if start < end {
                let provider = String(reason[start..<end])
                return String(format: L("Re-sign in to %@ in Settings to load calendar events."), provider)
            }
        }
        return L(reason)
    }

    private func dayLabel(_ day: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = LocalizationManager.shared.effectiveLocale
        formatter.setLocalizedDateFormatFromTemplate("EEEE d MMMM")
        let date = formatter.string(from: day)
        if Calendar.current.isDateInToday(day) { return "\(L("Today")) (\(date))" }
        if Calendar.current.isDateInTomorrow(day) { return "\(L("Tomorrow")) (\(date))" }
        return date
    }
}

private struct CalendarEventDetailView: View {
    let event: CalendarEvent
    let sourceLabel: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var isHoveringClose = false
    @State private var showRefreshSpinner = false
    @State private var refreshSpinnerShownAt: Date?
    @State private var refreshSpinnerHideTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(event.title.isEmpty ? L("Untitled event") : event.title).font(.title2.bold())
                    Text(sourceLabel).font(.subheadline).foregroundStyle(.secondary)
                    Label {
                        if event.isAllDay {
                            Text(event.start.formatted(.dateTime.day().month(.wide).year().locale(locale)))
                            Text(L("All day"))
                        } else {
                            Text(event.start.formatted(.dateTime.weekday(.wide).day().month(.wide).hour().minute().locale(locale)))
                            Text(event.end.formatted(.dateTime.day().month(.wide).hour().minute().locale(locale)))
                        }
                    } icon: { Image(systemName: "clock") }
                    if !event.location.isEmpty { Label(event.location, systemImage: "mappin.and.ellipse") }
                    if !event.organizer.isEmpty { Label(event.organizer, systemImage: "person") }
                    if !event.details.isEmpty {
                        Text(Self.plainText(event.details)).textSelection(.enabled)
                    }
                    if let url = event.joinURL {
                        Link(destination: url) { Label(L("Join meeting"), systemImage: "video") }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("calendarJoinMeetingLink")
                    }
                    if let url = event.sourceURL {
                        Link(L("Open in calendar"), destination: url)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    PopupHeaderView(title: event.title) { dismiss() }
                        .accessibilityIdentifier("calendarEventDoneButton")
                    Divider()
                }
            }
            .accessibilityIdentifier("calendarEventDetails")
        }
        #if os(macOS)
        .frame(width: 440, height: 460)
        #endif
    }

    private static func plainText(_ text: String) -> String {
        text.replacingOccurrences(of: "(?i)<br\\s*/?>|</p>", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}
