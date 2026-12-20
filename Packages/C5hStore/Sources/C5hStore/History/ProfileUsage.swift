import C5hCore
import Foundation
import GRDB

public struct AccountSummary: Codable, Sendable {
    public struct Metrics: Codable, Sendable {
        public var lifetimeTokens, peakDailyTokens, longestRunningTurnSec, currentStreakDays, longestStreakDays: Int?
    }
    public struct Day: Codable, Sendable {
        public let startDate: String
        public let tokens: Int
    }
    public var summary: Metrics?
    public var dailyUsageBuckets: [Day]?
}

extension HistoryStore {
    // Reuse the same migrations and window reconciliation for every isolated login.
    public func usageDatabase(_ p: AgentProfile) async throws -> Database {
        if p.id == p.agent.rawValue { return database }
        let url = directory.appendingPathComponent("Profiles").appendingPathComponent(historyDigest(p.id) + ".sqlite")
        let db = try Database.open(at: url)
        try await Seed.runIfNeeded(database: db)
        return db
    }

    public func afterTrigger(id: String, command: CommandRun) async throws -> ActualWindow5h? {
        guard command.status == .succeeded, let p = try await profiles().first(where: { $0.id == id })
        else { return nil }
        return try await poll(p, trigger: command)
    }

    public func refresh(_ p: AgentProfile, manual: Bool = false) async throws {
        let settings = try await policy(p.id)
        guard settings.enabled, settings.live, p.monitored, let account = p.account else { return }
        let now = Date().timeIntervalSince1970
        let interval =
            try await GRDBAppSettingsRepository(database: database)
            .get(AppSettingsKeys.usageRefreshIntervalSeconds(for: p.agent), as: Int.self) ?? 300
        let due = try await database.writer.write { db -> (Bool, Bool) in
            try db.execute(sql: "INSERT OR IGNORE INTO source_coverage(profile) VALUES(?)", arguments: [p.id])
            guard
                let row = try Row.fetchOne(db, sql: "SELECT * FROM source_coverage WHERE profile=?", arguments: [p.id])
            else { return (false, false) }
            let last: Double = row["refreshed"] ?? 0
            let lastSummary: Double = row["summarized"] ?? 0
            guard manual || now - last >= Double(max(30, interval)) else { return (false, false) }
            try db.execute(
                sql: "UPDATE source_coverage SET refreshed=?,pollError=NULL WHERE profile=?", arguments: [now, p.id])
            return (true, manual || now - lastSummary >= 21600)
        }
        guard due.0 else { return }
        if settings.categories.contains(.limits), p.id != p.agent.rawValue || manual {
            _ = try await poll(p)
        }
        guard due.1 else { return }
        if settings.categories.contains(.cost),
            let current = await p.observedPlan(cli: try await cli(p.agent)), current.identity == p.identity
        {
            try await database.writer.write { db in
                guard try Self.policy(p.id, db: db) == settings else { throw ArchiveError.changed }
                let last = try String.fetchOne(
                    db, sql: "SELECT plan FROM account_plan_history WHERE account=? ORDER BY time DESC LIMIT 1",
                    arguments: [account])
                if last != current.plan {
                    try db.execute(
                        sql: "INSERT INTO account_plan_history VALUES(?,?,?)", arguments: [account, now, current.plan])
                }
            }
        }
        guard p.agent == .codex, settings.categories.contains(.tokens) else {
            try await database.writer.write { db in
                try db.execute(sql: "UPDATE source_coverage SET summarized=? WHERE profile=?", arguments: [now, p.id])
            }
            return
        }
        let executable = try await cli(p.agent)
        guard let key = p.identity, await p.identify(cli: executable) == key else { throw ArchiveError.identity }
        let raw = try await CodexAppServerClient(executableURL: executable, environment: p.environment).read(.usage)
        let summary = try JSONDecoder().decode(AccountSummary.self, from: Data(raw.utf8))
        guard await p.identify(cli: executable) == key else { throw ArchiveError.identity }
        try await database.writer.write { db in
            guard try Self.policy(p.id, db: db) == settings else { throw ArchiveError.changed }
            let insert = try db.makeStatement(sql: "INSERT OR REPLACE INTO account_usage_summaries VALUES(?,?,?,?)")
            if let metrics = summary.summary {
                try insert.execute(arguments: [account, "*", try JSONEncoder().encode(metrics), now])
            }
            for day in summary.dailyUsageBuckets ?? [] {
                try insert.execute(arguments: [account, day.startDate, try JSONEncoder().encode(day), now])
            }
            try db.execute(sql: "UPDATE source_coverage SET summarized=? WHERE profile=?", arguments: [now, p.id])
        }
    }

    public func summary(_ account: String) async throws -> AccountSummary {
        try await database.writer.read { db in
            let rows = try Row.fetchAll(
                db, sql: "SELECT day,value FROM account_usage_summaries WHERE account=? ORDER BY day",
                arguments: [account])
            var result = AccountSummary(summary: nil, dailyUsageBuckets: [])
            for row in rows {
                if row["day"] as String == "*" {
                    result.summary = try JSONDecoder().decode(AccountSummary.Metrics.self, from: row["value"])
                } else {
                    result.dailyUsageBuckets?.append(
                        try JSONDecoder().decode(AccountSummary.Day.self, from: row["value"]))
                }
            }
            return result
        }
    }

    private func poll(_ p: AgentProfile, trigger: CommandRun? = nil) async throws -> ActualWindow5h? {
        guard await GRDBAppSettingsRepository(database: database).permitsQuota(p.agent, profileID: p.id)
        else { return nil }
        guard let key = p.identity else { throw ArchiveError.identity }
        let db = try await usageDatabase(p)
        let snapshots = GRDBUsageSnapshotRepository(database: db)
        let five = GRDBActualWindow5hRepository(database: db)
        let seven = GRDBActualWindow7dRepository(database: db)
        let fetcher = UsageFetcher.make(
            usageSnapshotRepository: snapshots, actual5hRepository: five, actual7dRepository: seven)
        let executable = try await cli(p.agent)
        if trigger == nil {
            let gate = UsageCheckGate.make(
                appSettings: GRDBAppSettingsRepository(database: database),
                actual5hRepository: five, plannedWindowRepository: GRDBPlannedWindowRepository(database: database),
                usageSnapshotRepository: snapshots, currentAccountKey: { _ in await p.identify(cli: executable) },
                localActivityDetector: ClaudeLocalActivityDetector(
                    projectsDirectory: URL(fileURLWithPath: p.root)
                        .appendingPathComponent("projects")), profileID: p.id)
            guard await gate.shouldCheck(providerID: p.agent) else { return nil }
        }
        guard await p.identify(cli: executable) == key else { throw ArchiveError.identity }
        var usage = Usage.accountTagged(providerID: p.agent, executableURL: executable, environment: p.environment)
        if p.id != p.agent.rawValue {
            usage.lockConfiguration.directory = directory.appendingPathComponent("Locks").appendingPathComponent(
                historyDigest(key))
        }
        if let trigger {
            let probe = usage
            let commands = GRDBCommandRunRepository(database: database)
            let resolver = ActiveWindowResolver(
                fetcher: fetcher,
                snapshotFetch: { _ in
                    let result = try await probe.collect()
                    guard result.accountKey == key else { throw ArchiveError.identity }
                    return result
                },
                activeWindowFetch: { agent, now in
                    let window = try await five.fetchActiveWindow(providerID: agent, at: now)
                    return window?.accountKey == key ? window : nil
                }, updateActualWindow: { try await five.update($0) },
                awaitActiveWindow: { agent, now in
                    let window = try await five.awaitActiveWindow(providerID: agent, at: now)
                    return window?.accountKey == key ? window : nil
                }, triggerAttributionFetch: { try await commands.fetchAttributionEvidence(id: $0) },
                latestSnapshotFetch: { try await snapshots.fetchLatest(providerID: $0, accountKey: key) })
            return await resolver.resolveTriggeredWindow(
                providerID: p.agent, commandRunID: trigger.id, now: trigger.startedAt)
        }
        let snapshot = await fetcher.reconciled(try await usage.collect())
        guard snapshot.accountKey == key else { throw ArchiveError.identity }
        try await snapshots.create(snapshot)
        if let weekly = try fetcher.derived7d(from: snapshot) {
            try await seven.upsertByEndAt(weekly, tolerance: UsageFetcher.dedupTolerance)
        }
        if let window = try fetcher.derived5h(from: snapshot, now: snapshot.capturedAt) {
            try await five.upsertByEndAt(window)
            return window
        }
        return nil
    }
}
