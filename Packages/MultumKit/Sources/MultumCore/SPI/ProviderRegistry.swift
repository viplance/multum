import Foundation

/// Thread-safe registry of all available messenger & email providers.
public final class ProviderRegistry: @unchecked Sendable {
    public static let shared = ProviderRegistry()

    private let lock = NSLock()
    private var providers: [ProviderID: any MessengerProvider] = [:]
    private var orderedIDs: [ProviderID] = []

    public init() {}

    public func register(_ provider: any MessengerProvider) {
        lock.lock()
        defer { lock.unlock() }
        let id = provider.descriptor.id
        if providers[id] == nil {
            orderedIDs.append(id)
        }
        providers[id] = provider
    }

    public func provider(for id: ProviderID) -> (any MessengerProvider)? {
        lock.lock()
        defer { lock.unlock() }
        return providers[id]
    }

    public func descriptor(for id: ProviderID) -> ProviderDescriptor? {
        provider(for: id)?.descriptor
    }

    public func allDescriptors() -> [ProviderDescriptor] {
        lock.lock()
        defer { lock.unlock() }
        return orderedIDs.compactMap { providers[$0]?.descriptor }
    }

    public func allProviders() -> [any MessengerProvider] {
        lock.lock()
        defer { lock.unlock() }
        return orderedIDs.compactMap { providers[$0] }
    }
}
