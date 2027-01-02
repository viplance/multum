import Foundation
import MultumCore

extension AppState {
    public func setAccountActive(accountID: UUID, active: Bool) async {
        guard let store, let idx = accounts.firstIndex(where: { $0.id == accountID }) else { return }
        var updated = accounts[idx]
        updated.isActive = active
        updated.status = active ? .connected : .disconnected
        do {
            try await store.upsertAccount(updated)
            accounts[idx] = updated
            rebuildSidebarConversations()
            if active {
                markAccountConnected(accountID)
                await syncNow()
                await refreshCalendar()
            } else {
                endAccountSync(accountID: accountID)
                liveReceiverTasks.removeValue(forKey: accountID)?.cancel()
                clearBufferedNativeEvents(for: accountID)
                calendarAgenda.removeEvents(for: accountID)
                if let provider = registry.provider(for: updated.providerID) {
                    await provider.disconnect(account: updated)
                }
                markAccountDisconnected(accountID)
            }
        } catch {
            lastSyncBanner = error.localizedDescription
        }
    }

    public func setNotificationsEnabled(accountID: UUID, enabled: Bool) async {
        guard let store else { return }
        do {
            try await store.setNotificationsEnabled(accountID: accountID, enabled: enabled)
            if let idx = accounts.firstIndex(where: { $0.id == accountID }) {
                accounts[idx].notificationsEnabled = enabled
            }
        } catch {
            lastSyncBanner = error.localizedDescription
        }
    }

    public func deleteAccount(id: UUID) async {
        guard let store else { return }
        endAccountSync(accountID: id)
        liveReceiverTasks.removeValue(forKey: id)?.cancel()
        clearBufferedNativeEvents(for: id)
        nativeProtocols.logout(accountID: id)
        webBridge.evict(accountID: id)
        if let acc = account(for: id), let provider = registry.provider(for: acc.providerID) {
            await provider.disconnect(account: acc)
        }
        keychain.delete(for: id)
        try? await store.deleteAccount(id: id)
        if selectedConversation?.accountID == id {
            selectedConversationID = nil
            messages = []
        }
        if activeTelegramWebApp?.accountID == id {
            activeTelegramWebApp = nil
        }
        #if os(macOS)
        TelegramWebAppWindowController.shared.closeIfAccount(id)
        #endif
        await reloadAll()
    }
}
