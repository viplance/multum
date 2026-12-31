import SwiftUI
import MultumCore
#if os(macOS)
import AppKit
#endif

/// Monitors upcoming calendar events and displays a system-wide draggable floating stack on macOS:
/// - **Yellow** card starting 15 minutes before the event begins.
/// - **Red** card once the event starts (replaces the yellow card in place, or opens a new one if closed).
/// Multiple simultaneous reminders are shown stacked vertically.
@MainActor
public final class CalendarReminderPresenter {
    public static let shared = CalendarReminderPresenter()
    public static let enabledDefaultsKey = "calendarRemindersEnabled"

    public var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: Self.enabledDefaultsKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.enabledDefaultsKey)
            if !newValue { dismiss() }
        }
    }

    enum Phase: Equatable {
        case soon    // yellow: <= 15 min before start
        case ongoing // red: started and not yet ended
    }

    struct ReminderItem: Identifiable, Equatable {
        var id: String { event.id }
        let event: CalendarEvent
        var phase: Phase
    }

    private var timerTask: Task<Void, Never>?
    private var shownSoonIDs = Set<String>()
    private var shownOngoingIDs = Set<String>()
    private var activeReminders: [ReminderItem] = []
    private var isUserInCall: (@MainActor (CalendarEvent) -> Bool)?
    #if os(macOS)
    private var panel: NSPanel?
    #endif

    public func startMonitoring(
        eventsProvider: @escaping @MainActor () -> [CalendarEvent],
        isUserInCall: (@MainActor (CalendarEvent) -> Bool)? = nil
    ) {
        self.isUserInCall = isUserInCall
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                self.evaluate(events: eventsProvider(), now: Date())
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    public func stop() {
        timerTask?.cancel()
        timerTask = nil
        dismiss()
    }

    public func dismiss() {
        activeReminders.removeAll()
        #if os(macOS)
        panel?.orderOut(nil)
        panel = nil
        #endif
    }

    public func dismiss(eventID: String) {
        activeReminders.removeAll { $0.id == eventID }
        if activeReminders.isEmpty {
            dismiss()
        } else {
            renderPanel()
        }
    }

    private func evaluate(events: [CalendarEvent], now: Date) {
        guard isEnabled else {
            if !activeReminders.isEmpty { dismiss() }
            return
        }
        let nonAllDay = events.filter { !$0.isAllDay && $0.end > now }
        var changed = false

        // Drop reminders for events that have already ended or where the user is confirmed to be in this call.
        let beforeCount = activeReminders.count
        activeReminders.removeAll { item in
            item.event.end <= now || (item.event.joinURL != nil && (isUserInCall?(item.event) ?? false))
        }
        if activeReminders.count != beforeCount { changed = true }

        // Upgrade or add events that have started (ongoing -> red).
        for event in nonAllDay where event.start <= now && !shownOngoingIDs.contains(event.id) {
            if event.joinURL != nil && (isUserInCall?(event) ?? false) {
                continue
            }
            shownOngoingIDs.insert(event.id)
            shownSoonIDs.insert(event.id)
            if let idx = activeReminders.firstIndex(where: { $0.id == event.id }) {
                activeReminders[idx] = ReminderItem(event: event, phase: .ongoing)
            } else {
                activeReminders.insert(ReminderItem(event: event, phase: .ongoing), at: 0)
            }
            changed = true
        }

        // Add events starting within 15 minutes (soon -> yellow).
        for event in nonAllDay {
            let until = event.start.timeIntervalSince(now)
            if until > 0 && until <= 15 * 60 && !shownSoonIDs.contains(event.id) {
                if event.joinURL != nil && (isUserInCall?(event) ?? false) {
                    continue
                }
                shownSoonIDs.insert(event.id)
                activeReminders.append(ReminderItem(event: event, phase: .soon))
                changed = true
            }
        }

        if changed {
            if activeReminders.isEmpty {
                dismiss()
            } else {
                renderPanel()
            }
        }
    }

    #if os(macOS)
    private var dragStartMouse: NSPoint?
    private var dragStartOrigin: NSPoint?

    func handleDragChanged() {
        guard let panel else { return }
        let mouse = NSEvent.mouseLocation
        if let startMouse = dragStartMouse, let startOrigin = dragStartOrigin {
            panel.setFrameOrigin(NSPoint(
                x: startOrigin.x + (mouse.x - startMouse.x),
                y: startOrigin.y + (mouse.y - startMouse.y)
            ))
        } else {
            dragStartMouse = mouse
            dragStartOrigin = panel.frame.origin
        }
    }

    func handleDragEnded() {
        dragStartMouse = nil
        dragStartOrigin = nil
    }
    #endif

    private func renderPanel() {
        #if os(macOS)
        let view = CalendarReminderStackView(
            items: activeReminders,
            onCloseItem: { [weak self] id in self?.dismiss(eventID: id) }
        )
        let hosting = NSHostingController(rootView: view)
        let cardWidth: CGFloat = 400
        let estimatedHeight = CGFloat(activeReminders.count) * 168 + CGFloat(max(0, activeReminders.count - 1)) * 10
        let targetSize = NSSize(width: cardWidth, height: min(estimatedHeight, 760))
        hosting.view.frame = NSRect(origin: .zero, size: targetSize)

        if let existing = panel {
            let prevTop = existing.frame.maxY
            let prevX = existing.frame.origin.x
            existing.contentViewController = hosting
            existing.setContentSize(targetSize)
            existing.setFrameOrigin(NSPoint(x: prevX, y: prevTop - targetSize.height))
            existing.orderFrontRegardless()
        } else {
            let p = NSPanel(
                contentRect: NSRect(origin: .zero, size: targetSize),
                styleMask: [.nonactivatingPanel, .borderless],
                backing: .buffered,
                defer: false
            )
            p.isFloatingPanel = true
            p.isMovable = true
            p.isMovableByWindowBackground = true
            p.level = .screenSaver
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = true
            p.hidesOnDeactivate = false
            p.contentViewController = hosting
            if let screen = NSScreen.main ?? NSScreen.screens.first {
                let frame = screen.visibleFrame
                let origin = NSPoint(
                    x: frame.midX - targetSize.width / 2,
                    y: frame.midY - targetSize.height / 2
                )
                p.setFrameOrigin(origin)
            }
            panel = p
            p.orderFrontRegardless()
        }
        #endif
    }
}

private struct CalendarReminderStackView: View {
    let items: [CalendarReminderPresenter.ReminderItem]
    let onCloseItem: (String) -> Void

    var body: some View {
        VStack(spacing: 10) {
            ForEach(items) { item in
                CalendarReminderPopupView(
                    event: item.event,
                    phase: item.phase,
                    onClose: { onCloseItem(item.id) }
                )
            }
        }
        .frame(width: 400)
        #if os(macOS)
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { _ in
                    CalendarReminderPresenter.shared.handleDragChanged()
                }
                .onEnded { _ in
                    CalendarReminderPresenter.shared.handleDragEnded()
                }
        )
        #endif
    }
}

private struct CalendarReminderPopupView: View {
    let event: CalendarEvent
    let phase: CalendarReminderPresenter.Phase
    let onClose: () -> Void

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()

    private var accentColor: Color {
        phase == .ongoing
            ? Color(.sRGB, red: 0.85, green: 0.16, blue: 0.16, opacity: 1)
            : Color(.sRGB, red: 0.96, green: 0.78, blue: 0.14, opacity: 1)
    }

    private var foregroundColor: Color {
        phase == .ongoing ? .white : .black
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: phase == .ongoing ? "bell.badge.fill" : "clock.fill")
                    .font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text(phase == .ongoing ? L("Meeting started") : L("Starting soon"))
                        .font(.caption.weight(.bold))
                        .textCase(.uppercase)
                    Text(event.title)
                        .font(.headline)
                        .lineLimit(2)
                }
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(foregroundColor.opacity(0.15)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("Close"))
            }

            HStack(spacing: 6) {
                Image(systemName: "calendar")
                    .font(.subheadline)
                Text("\(Self.timeFormatter.string(from: event.start)) – \(Self.timeFormatter.string(from: event.end))")
                    .font(.subheadline.weight(.medium))
            }

            if let joinURL = event.joinURL {
                HStack {
                    Spacer()
                    Button {
                        #if os(macOS)
                        NSWorkspace.shared.open(joinURL)
                        #endif
                        onClose()
                    } label: {
                        Label(L("Join call"), systemImage: "video.fill")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .background(Capsule().fill(foregroundColor.opacity(0.18)))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .foregroundStyle(foregroundColor)
        .padding(18)
        .frame(width: 400)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(accentColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(foregroundColor.opacity(0.25), lineWidth: 1)
        )
    }
}
