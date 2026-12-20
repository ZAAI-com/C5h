import Foundation
import Testing
import GRDB
@testable import C5hStore
@testable import C5hCore

@Suite("Account key persistence")
struct AccountKeyRepositoryTests {
    private let base = Date(timeIntervalSince1970: 1_793_750_400) // 2026-11-04 00:00 UTC

    @Test("v6 adds account_key to snapshots and both window tables, plus the lookup index")
    func migrationAddsColumnsAndIndex() async throws {
        let db = try Database.inMemory()
        let (columns, indexes) = try await db.writer.read { db in
            let columns = try ["usage_snapshots", "actual_windows_5h", "actual_windows_7d"].map { table in
                try db.columns(in: table).map(\.name)
            }
            let indexes = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index'")
            return (columns, indexes)
        }
        #expect(columns.allSatisfy { $0.contains("account_key") })
        #expect(indexes.contains("idx_usage_snapshots_account"))
    }

    @Test("Snapshots round-trip their account, and the current account skips untagged ones")
    func currentAccountIsLatestTaggedSnapshot() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let repo = GRDBUsageSnapshotRepository(database: db)

        #expect(try await repo.fetchCurrentAccountKey(providerID: .claude) == nil)

        try await repo.create(snapshot(hours: 1, key: "A"))
        try await repo.create(snapshot(hours: 2, key: "B"))
        try await repo.create(snapshot(hours: 3, key: nil))

        #expect(try await repo.fetchLatest(providerID: .claude)?.accountKey == nil)
        #expect(try await repo.fetchCurrentAccountKey(providerID: .claude) == "B")
        #expect(try await repo.fetchCurrentAccountKey(providerID: .codex) == nil)
        #expect(await repo.accountScope(providerID: .claude) == AccountScope(current: "B"))
        let stored = try await repo.fetchInRange(
            providerID: .claude,
            interval: DateInterval(start: base, duration: 86_400)
        )
        #expect(stored.map(\.accountKey) == ["A", "B", nil])
    }

    @Test("Two accounts' weekly windows with the same end keep separate rows")
    func weeklyUpsertKeepsAccountsApart() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let repo = GRDBActualWindow7dRepository(database: db)
        let start = base.addingTimeInterval(-2 * 86_400)

        try await repo.upsertByEndAt(weekly(start: start, used: 24, key: "A"), tolerance: 60)
        try await repo.upsertByEndAt(weekly(start: start, used: 0, key: "B"), tolerance: 60)
        try await repo.upsertByEndAt(weekly(start: start, used: 7, key: "B"), tolerance: 60)
        try await repo.upsertByEndAt(weekly(start: start, used: 26, key: "A"), tolerance: 60)

        let rows = try await repo.fetchAll()
        #expect(rows.count == 2)
        #expect(rows.first { $0.accountKey == "A" }?.usedPercentage == 26)
        #expect(rows.first { $0.accountKey == "B" }?.usedPercentage == 7)
    }

    @Test("A failed lookup after switching back to A leaves both accounts' weekly windows intact")
    func untaggedWeeklyReadingCannotOverwriteTaggedRows() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let repo = GRDBActualWindow7dRepository(database: db)
        let start = base.addingTimeInterval(-2 * 86_400)
        try await repo.upsertByEndAt(weekly(start: start, used: 24, key: "A"))
        try await repo.upsertByEndAt(weekly(start: start, used: 7, key: "B"))
        try await repo.upsertByEndAt(weekly(start: start, used: 26, key: "A"))
        let before = try await repo.fetchAll()

        var unknown = weekly(start: start, used: 28, key: nil)
        unknown.usageSnapshotID = UUID()
        try await repo.upsertByEndAt(unknown)

        let after = try await repo.fetchAll()
        #expect(after.count == 2)
        #expect(Set(after) == Set(before))
    }

    @Test("An untagged 5h correction cannot move a tagged reset or replace a triggered window")
    func untaggedFiveHourReadingCannotOverwriteTaggedRows() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let repo = GRDBActualWindow5hRepository(database: db)
        try await repo.upsertByEndAt(fiveHour(start: base, key: "A"))
        var triggered = fiveHour(start: base, key: "B")
        triggered.source = .c5hTriggered
        triggered.commandRunID = UUID()
        try await repo.upsertByEndAt(triggered)
        let before = try await repo.fetchAll()

        // The first correction matches by reset, the second only by overlap.
        for offset in [30.0, 3600.0] {
            try await repo.upsertByEndAt(fiveHour(start: base.addingTimeInterval(offset), key: nil))
            let after = try await repo.fetchAll()
            #expect(after.count == 2)
            #expect(Set(after) == Set(before))
        }
    }

    @Test("The first tagged upsert adopts the untagged row instead of duplicating it")
    func taggedUpsertAdoptsLegacyRow() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let weeklyRepo = GRDBActualWindow7dRepository(database: db)
        let fiveHourRepo = GRDBActualWindow5hRepository(database: db)
        let weekStart = base.addingTimeInterval(-2 * 86_400)
        let windowStart = base.addingTimeInterval(14 * 3600)

        try await weeklyRepo.upsertByEndAt(weekly(start: weekStart, used: 20, key: nil), tolerance: 60)
        try await weeklyRepo.upsertByEndAt(weekly(start: weekStart, used: 24, key: "A"), tolerance: 60)
        try await fiveHourRepo.upsertByEndAt(fiveHour(start: windowStart, key: nil), tolerance: 60)
        try await fiveHourRepo.upsertByEndAt(fiveHour(start: windowStart, key: "A"), tolerance: 60)

        let weeklyRows = try await weeklyRepo.fetchAll()
        #expect(weeklyRows.count == 1)
        #expect(weeklyRows.first?.accountKey == "A")
        #expect(weeklyRows.first?.usedPercentage == 24)
        let fiveHourRows = try await fiveHourRepo.fetchAll()
        #expect(fiveHourRows.count == 1)
        #expect(fiveHourRows.first?.accountKey == "A")
    }

    @Test("Two accounts' 5h windows with the same end keep separate rows")
    func fiveHourUpsertKeepsAccountsApart() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let repo = GRDBActualWindow5hRepository(database: db)
        let start = base.addingTimeInterval(14 * 3600)

        try await repo.upsertByEndAt(fiveHour(start: start, key: "A"), tolerance: 60)
        try await repo.upsertByEndAt(fiveHour(start: start, key: "B"), tolerance: 60)

        #expect(Set(try await repo.fetchAll().map(\.accountKey)) == ["A", "B"])
    }

    @Test("The active-window lookup ignores another account's open window")
    func activeWindowIsScopedToCurrentAccount() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let snapshots = GRDBUsageSnapshotRepository(database: db)
        let windows = GRDBActualWindow5hRepository(database: db)
        let weeklyRepo = GRDBActualWindow7dRepository(database: db)
        let now = base.addingTimeInterval(13 * 3600)

        // Account B's window covers `now`; A's ended earlier.
        try await windows.create(fiveHour(start: base.addingTimeInterval(7 * 3600), key: "A"))
        try await windows.create(fiveHour(start: base.addingTimeInterval(11 * 3600), key: "B"))
        try await weeklyRepo.create(weekly(start: base.addingTimeInterval(-86_400), used: 30, key: "A"))
        try await weeklyRepo.create(weekly(start: base, used: 5, key: "B"))

        // No tagged snapshot yet: unscoped, as before tagging.
        #expect(try await windows.fetchActiveWindow(providerID: .claude, at: now)?.accountKey == "B")
        #expect(try await weeklyRepo.fetchLatest(providerID: .claude)?.accountKey == "B")

        try await snapshots.create(snapshot(hours: 12.9, key: "A"))
        #expect(try await windows.fetchActiveWindow(providerID: .claude, at: now) == nil)
        #expect(try await weeklyRepo.fetchLatest(providerID: .claude)?.accountKey == "A")

        // An untagged (legacy) window stays visible to the current account.
        let legacy = fiveHour(start: base.addingTimeInterval(12 * 3600), key: nil)
        try await windows.create(legacy)
        #expect(try await windows.fetchActiveWindow(providerID: .claude, at: now)?.id == legacy.id)
    }

    // MARK: Helpers

    private func snapshot(hours: Double, key: String?) -> UsageSnapshot {
        UsageSnapshot(
            providerID: .claude,
            capturedAt: base.addingTimeInterval(hours * 3600),
            rawJSON: "{}",
            normalizedJSON: "{}",
            accountKey: key
        )
    }

    private func weekly(start: Date, used: Double, key: String?) -> ActualWindow7d {
        ActualWindow7d(
            providerID: .claude,
            startAt: start,
            usedPercentage: used,
            source: .detectedFromUsage,
            confidence: .estimated,
            accountKey: key
        )
    }

    private func fiveHour(start: Date, key: String?) -> ActualWindow5h {
        ActualWindow5h(
            providerID: .claude,
            startAt: start,
            source: .detectedFromUsage,
            confidence: .estimated,
            accountKey: key
        )
    }
}
