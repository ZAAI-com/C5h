import Foundation
import GRDB
import C5hCore

public protocol UsageSnapshotRepository: Sendable {
    func create(_ snapshot: UsageSnapshot) async throws
    func fetchLatest(providerID: ProviderID) async throws -> UsageSnapshot?
    /// Newest snapshot of the login `accountKey`; any login's when nil.
    func fetchLatest(providerID: ProviderID, accountKey: String?) async throws -> UsageSnapshot?
    func fetchInRange(providerID: ProviderID, interval: DateInterval) async throws -> [UsageSnapshot]
    /// Account of the provider's latest snapshot that carries one. After the
    /// CLI switches login, this stays the previous login until a snapshot of
    /// the new login is recorded. nil when no snapshot is tagged.
    func fetchCurrentAccountKey(providerID: ProviderID) async throws -> String?
}

public extension UsageSnapshotRepository {
    /// Stores without account tagging have no current account.
    func fetchCurrentAccountKey(providerID: ProviderID) async throws -> String? { nil }

    /// Stores without account tagging return the provider's newest snapshot.
    func fetchLatest(providerID: ProviderID, accountKey: String?) async throws -> UsageSnapshot? {
        try await fetchLatest(providerID: providerID)
    }

    /// The scope consumers apply to this provider's readings and windows. A
    /// failed lookup degrades to unscoped (the behavior before tagging) rather
    /// than hiding data.
    func accountScope(providerID: ProviderID) async -> AccountScope {
        AccountScope(current: (try? await fetchCurrentAccountKey(providerID: providerID)) ?? nil)
    }

    /// `accountScope(providerID:)` for every provider.
    func accountScopes() async -> ProviderAccountScopes {
        var scopes: [ProviderID: AccountScope] = [:]
        for providerID in ProviderID.allCases {
            scopes[providerID] = await accountScope(providerID: providerID)
        }
        return ProviderAccountScopes(scopes)
    }

    /// Keep the reading alongside its limits so the gate can verify its age
    /// and login. An inconclusive screen must never refresh either one.
    internal func latestLimitReading(
        providerID: ProviderID,
        since start: Date,
        through now: Date
    ) async throws -> (snapshot: UsageSnapshot, limits: ProviderUsageLimits)? {
        // fetchInRange excludes its end. Include readings captured at now,
        // even at the store's millisecond precision.
        let snapshots = try await fetchInRange(
            providerID: providerID,
            interval: DateInterval(start: start, end: now.addingTimeInterval(0.001))
        )
        let scope = AccountScope(current: try await fetchCurrentAccountKey(providerID: providerID))
        for snapshot in scope.filter(snapshots).sorted(by: { $0.capturedAt > $1.capturedAt })
            where snapshot.capturedAt <= now {
            if let limits = ProviderUsageLimits.from(snapshot: snapshot) {
                return (snapshot, limits)
            }
        }
        return nil
    }

    /// Display the last reported plan for up to a day. Automatic checks use
    /// a shorter lookback and also verify the live login.
    func latestUsageLimits(providerID: ProviderID, now: Date = .now) async -> ProviderUsageLimits? {
        try? await latestLimitReading(
            providerID: providerID,
            since: now.addingTimeInterval(-24 * 3600),
            through: now
        )?.limits
    }

    func isWeeklyOnly(providerID: ProviderID) async -> Bool {
        await latestUsageLimits(providerID: providerID)?.isWeeklyOnly == true
    }
}

public struct GRDBUsageSnapshotRepository: UsageSnapshotRepository {
    let writer: any DatabaseWriter

    public init(database: Database) {
        self.writer = database.writer
    }

    public func create(_ snapshot: UsageSnapshot) async throws {
        let record = UsageSnapshotRecord(from: snapshot)
        try await writer.write { db in
            try record.insert(db)
        }
    }

    public func fetchLatest(providerID: ProviderID) async throws -> UsageSnapshot? {
        try await fetchLatest(providerID: providerID, accountKey: nil)
    }

    public func fetchLatest(providerID: ProviderID, accountKey: String?) async throws -> UsageSnapshot? {
        let record = try await writer.read { db in
            var request = UsageSnapshotRecord
                .filter(Column("provider_id") == providerID.rawValue)
            if let accountKey {
                request = request.filter(Column("account_key") == accountKey)
            }
            return try request
                .order(Column("captured_at").desc)
                .fetchOne(db)
        }
        return try record?.toUsageSnapshot()
    }

    public func fetchInRange(
        providerID: ProviderID,
        interval: DateInterval
    ) async throws -> [UsageSnapshot] {
        let startStr = DateTimeService.formatUTC(interval.start)
        let endStr = DateTimeService.formatUTC(interval.end)
        let records = try await writer.read { db in
            try UsageSnapshotRecord
                .filter(Column("provider_id") == providerID.rawValue)
                .filter(Column("captured_at") >= startStr)
                .filter(Column("captured_at") < endStr)
                .order(Column("captured_at"))
                .fetchAll(db)
        }
        return try records.map { try $0.toUsageSnapshot() }
    }

    public func fetchCurrentAccountKey(providerID: ProviderID) async throws -> String? {
        try await writer.read { db in
            try String.fetchOne(
                db,
                sql: AccountKeySQL.currentAccountSelect,
                arguments: [providerID.rawValue]
            )
        }
    }
}
