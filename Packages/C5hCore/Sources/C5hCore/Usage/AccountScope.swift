import Foundation

/// Which provider account's readings and windows a consumer should see.
///
/// `current` is the account of the provider's latest tagged snapshot: the
/// last login a probe recorded, normally the one the CLI uses. After a login
/// switch it stays the previous account until the new login's first tagged
/// snapshot. A row is visible when it belongs to that account or carries no
/// account at all: untagged rows predate account tagging (or came from a probe
/// whose account lookup failed) and stay visible exactly as before. With no
/// current account, nothing is filtered.
public struct AccountScope: Sendable, Hashable {
    public let current: String?

    public init(current: String?) {
        self.current = current
    }

    /// Sees every row, the behavior before account tagging.
    public static let unscoped = AccountScope(current: nil)

    public func includes(_ accountKey: String?) -> Bool {
        guard let current, let accountKey else { return true }
        return accountKey == current
    }

    public func filter(_ snapshots: [UsageSnapshot]) -> [UsageSnapshot] {
        current == nil ? snapshots : snapshots.filter { includes($0.accountKey) }
    }

    public func filter(_ windows: [ActualWindow5h]) -> [ActualWindow5h] {
        current == nil ? windows : windows.filter { includes($0.accountKey) }
    }

    public func filter(_ windows: [ActualWindow7d]) -> [ActualWindow7d] {
        current == nil ? windows : windows.filter { includes($0.accountKey) }
    }
}

/// One `AccountScope` per provider, for consumers that read windows of every
/// provider in one query (the calendar, the dashboard). A provider without an
/// entry is unscoped.
public struct ProviderAccountScopes: Sendable, Hashable {
    public let byProvider: [ProviderID: AccountScope]

    public init(_ byProvider: [ProviderID: AccountScope] = [:]) {
        self.byProvider = byProvider
    }

    public subscript(providerID: ProviderID) -> AccountScope {
        byProvider[providerID] ?? .unscoped
    }

    public func filter(_ windows: [ActualWindow5h]) -> [ActualWindow5h] {
        windows.filter { self[$0.providerID].includes($0.accountKey) }
    }

    public func filter(_ windows: [ActualWindow7d]) -> [ActualWindow7d] {
        windows.filter { self[$0.providerID].includes($0.accountKey) }
    }

    public func filter(_ snapshots: [UsageSnapshot]) -> [UsageSnapshot] {
        snapshots.filter { self[$0.providerID].includes($0.accountKey) }
    }
}
