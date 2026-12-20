import C5hCore
import CryptoKit
import Foundation
import GRDB

public struct HistoryStore: Sendable {
    let database: Database
    let directory: URL
    private let testKey: SymmetricKey?
    public init(_ database: Database) {
        self.database = database
        directory = (database.url?.deletingLastPathComponent() ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("Archive")
        testKey = nil
    }
    init(_ database: Database, directory: URL, key: SymmetricKey) {
        self.database = database
        self.directory = directory
        testKey = key
    }
    func archive() throws -> LocalArchive { try LocalArchive(directory: directory, testKey: testKey) }

    public func prepare() async throws {
        for agent in ProviderID.allCases {
            try await save(.standard(agent), seed: true)
            if try await pending(agent) > 0 {
                // Only a single matching historical identity can automatically own old work.
                let known = try await database.writer.read { db in
                    try Int.fetchOne(
                        db, sql: "SELECT count(*) FROM legacy_default_identity WHERE provider_id=?",
                        arguments: [agent.rawValue])
                }
                if known == 1 { _ = try? await verify(.standard(agent)) }
            }
        }
    }

    public func profiles() async throws -> [AgentProfile] {
        try await database.writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT c.*, a.identity FROM connections c LEFT JOIN accounts a ON c.account=a.id ORDER BY c.rowid
                    """
            ).compactMap { row -> AgentProfile? in
                guard let provider = ProviderID(rawValue: row["agent"]) else { return nil }
                var p = AgentProfile(agent: provider, root: row["root"], label: row["label"], id: row["id"])
                p.account = row["account"]
                p.identity = row["identity"]
                p.monitored = row["monitored"]
                p.icon = row["icon"]
                p.color = row["color"]
                return p
            }
        }
    }

    public func save(_ profile: AgentProfile, seed: Bool = false) async throws {
        guard profile.root != "/", !profile.label.isEmpty else { throw ArchiveError.invalid }
        try await database.writer.write { db in
            let conflict =
                seed
                ? "ON CONFLICT DO NOTHING"
                : """
                ON CONFLICT(id) DO UPDATE SET label=excluded.label, color=excluded.color, icon=excluded.icon,
                monitored=excluded.monitored
                """
            try db.execute(
                sql: """
                    INSERT INTO connections(id,agent,root,label,color,icon,monitored) VALUES(?,?,?,?,?,?,?) \(conflict)
                    """,
                arguments: [
                    profile.id, profile.agent.rawValue, profile.root, profile.label,
                    profile.color, profile.icon, profile.monitored,
                ])
        }
    }

    public func policy(_ scope: String = "*") async throws -> CollectionPolicy {
        try await database.writer.read { try Self.policy(scope, db: $0) }
    }

    static func policy(_ scope: String, db: GRDB.Database) throws -> CollectionPolicy {
        func read(_ key: String) throws -> CollectionPolicy? {
            guard
                let data = try Data.fetchOne(
                    db, sql: "SELECT policy FROM collection_settings WHERE scope=?", arguments: [key])
            else { return nil }
            return try JSONDecoder().decode(CollectionPolicy.self, from: data)
        }
        let global = try read("*") ?? CollectionPolicy()
        guard scope != "*", var custom = try read(scope) else { return global }
        custom.enabled = custom.enabled && global.enabled
        custom.categories.formIntersection(global.categories)
        custom.live = custom.live && global.live
        custom.scan = custom.scan && global.scan
        custom.exclusions += global.exclusions.filter { !custom.exclusions.contains($0) }
        if global.days > 0 { custom.days = custom.days > 0 ? min(custom.days, global.days) : global.days }
        if global.limitMB > 0 {
            custom.limitMB = custom.limitMB > 0 ? min(custom.limitMB, global.limitMB) : global.limitMB
        }
        custom.from = max(custom.from, global.from)
        return custom
    }

    public func setPolicy(_ policy: CollectionPolicy?, scope: String = "*") async throws {
        try await database.writer.write { db in
            if var policy {
                guard policy.days >= 0, (0...Int.max / 1_048_576).contains(policy.limitMB) else {
                    throw ArchiveError.invalid
                }
                policy.exclusions = policy.exclusions.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
                if !policy.scan && policy.from == .distantPast { policy.from = Date() }
                if policy.scan { policy.from = .distantPast }
                try db.execute(
                    sql: "INSERT OR REPLACE INTO collection_settings VALUES(?,?)",
                    arguments: [scope, try JSONEncoder().encode(policy)])
            } else {
                try db.execute(sql: "DELETE FROM collection_settings WHERE scope=?", arguments: [scope])
            }
            try db.execute(
                sql: "UPDATE import_checkpoints SET modified=-1,signature='' WHERE ?='*' OR profile=?",
                arguments: [scope, scope])
        }
    }

    public func cli(_ provider: ProviderID) async throws -> URL {
        let settings = GRDBAppSettingsRepository(database: database)
        let path = try await settings.get(AppSettingsKeys.cliPath(for: provider), as: String.self)
        guard let cli = await DefaultCLIPathResolver().resolveCLI(named: provider.executableName, configuredPath: path)
        else { throw C5hError.cliNotFound(provider.executableName) }
        return cli
    }

    public func verify(_ profile: AgentProfile) async throws -> AgentProfile {
        guard let key = await profile.identify(cli: try await cli(profile.agent)) else { throw ArchiveError.identity }
        return try await bind(profile, key: key)
    }

    // A profile is pinned once. Switching its login invalidates outstanding work.
    func bind(_ profile: AgentProfile, key: String) async throws -> AgentProfile {
        let agent = profile.agent.rawValue
        try await database.writer.write { db in
            try db.execute(
                sql: "INSERT OR IGNORE INTO accounts VALUES(?,?,?)",
                arguments: [UUID().uuidString, agent, key])
            guard
                let account = try String.fetchOne(
                    db, sql: "SELECT id FROM accounts WHERE agent=? AND identity=?",
                    arguments: [agent, key])
            else { throw ArchiveError.identity }
            try db.execute(
                sql: """
                    UPDATE connections SET account=? WHERE id=? AND agent=? AND root=? AND (account IS NULL OR account=?)
                    """, arguments: [account, profile.id, agent, profile.root, account])
            guard db.changesCount == 1 else { throw ArchiveError.identity }
            if profile.id == agent {
                let prior = try String.fetchAll(
                    db,
                    sql: """
                        SELECT identity FROM legacy_default_identity WHERE provider_id=?
                        """, arguments: [agent])
                if prior == [key] {
                    try Self.bindLegacy(db, profile)
                }
            }
        }
        guard let result = try await profiles().first(where: { $0.id == profile.id }) else {
            throw ArchiveError.identity
        }
        return result
    }

    public func assignLegacy(_ profile: AgentProfile) async throws {
        guard profile.account != nil else { throw ArchiveError.identity }
        try await database.writer.write { try Self.bindLegacy($0, profile) }
    }

    static func bindLegacy(_ db: GRDB.Database, _ p: AgentProfile) throws {
        for table in ["planned_windows", "scheduled_prompts"] {
            try db.execute(
                sql: """
                    UPDATE \(table) SET profile_id=? WHERE profile_id IS NULL AND provider_id=? AND status IN ('scheduled','due','draft')
                    """, arguments: [p.id, p.agent.rawValue])
        }
    }

    public func pending(_ agent: ProviderID) async throws -> Int {
        try await database.writer.read { db in
            try Int.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) FROM scheduled_prompts WHERE profile_id IS NULL AND provider_id=? AND status IN ('scheduled','due')
                    """, arguments: [agent.rawValue]) ?? 0
        }
    }

    public func trigger(_ prompt: ScheduledPrompt, runner: any CommandRunning) async throws -> CommandRun {
        guard !prompt.prompt.hasPrefix("-"), !prompt.prompt.contains("\0") else {
            throw C5hError.schedulerError("Scheduled text cannot begin with a CLI option or contain a null byte.")
        }
        guard let id = prompt.profileID,
            let p = try await profiles().first(where: { $0.id == id && $0.agent == prompt.providerID }),
            let key = p.identity
        else { throw ArchiveError.identity }
        if let window = prompt.plannedWindowID {
            guard let planned = try await GRDBPlannedWindowRepository(database: database).fetch(id: window),
                planned.profileID == p.id, planned.providerID == p.agent, planned.status == .scheduled,
                planned.startAt == prompt.runAt
            else { throw ArchiveError.identity }
            // A window can open outside C5h after this plan was saved. Check
            // local evidence only, since probing Claude could open a window.
            try await checkWindow(p, at: Date())
        }
        let executable = try await cli(p.agent)
        guard await p.identify(cli: executable) == key else { throw ArchiveError.identity }
        var spec = Prompt(
            providerID: p.agent, executableURL: executable,
            input: TriggerPromptInput(prompt: prompt.prompt, projectPath: prompt.projectPath, mode: .newSession),
            environment: p.environment
        ).spec()
        spec.profileID = p.id
        let runID = UUID()
        if p.agent == .claude {
            spec.arguments.insert(contentsOf: ["--session-id", runID.uuidString.lowercased()], at: 0)
        } else {
            spec.arguments.insert("--json", at: 1)
        }
        let run = try await runner.run(spec, runID: runID)
        guard run.status == .succeeded else {
            throw C5hError.processLaunchFailed("Scheduled command failed. Check the selected profile.")
        }
        if let observed = p.agent == .claude
            ? runID.uuidString.lowercased()
            : run.parsedEventsJSON.flatMap({ try? JSONDecoder().decode(String.self, from: Data($0.utf8)) }),
            let settings = try? await policy(p.id), settings.enabled, settings.live
        {
            let session = historyDigest(p.agent.rawValue + "/" + observed)
            // Recording a completed command must never cause the scheduler to retry it.
            try? await database.writer.write { db in
                try db.execute(
                    sql: "INSERT OR IGNORE INTO verified_sessions VALUES(?,?,?,?)",
                    arguments: [session, p.id, p.account, runID.uuidString])
                try db.execute(
                    sql: "UPDATE sessions SET account=?,attribution='Verified' WHERE id=? AND profile=?",
                    arguments: [p.account, session, p.id])
            }
        }
        return run
    }
}

extension HistoryStore {
    private func checkWindow(_ p: AgentProfile, at date: Date) async throws {
        let db = try await usageDatabase(p)
        let windows = try await GRDBActualWindow5hRepository(database: db)
            .fetchWindows(for: DateInterval(start: date, duration: 1))
        if windows.contains(where: {
            $0.providerID == p.agent && $0.startAt <= date && date < $0.endAt
                && ($0.accountKey == p.identity || $0.accountKey == nil)
        }) {
            throw C5hError.schedulerError("The selected account already has an active window. Choose a later time.")
        }
    }

    public func schedule(_ p: AgentProfile, at date: Date, prompt: String, project: String?) async throws {
        guard date > Date(), !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !prompt.hasPrefix("-"), !prompt.contains("\0")
        else { throw ArchiveError.invalid }
        let profile = try await verify(p)
        try await checkWindow(profile, at: date)
        let window = PlannedWindow(
            providerID: p.agent, profileID: p.id, startAt: date, projectPath: project, status: .scheduled)
        let scheduled = ScheduledPrompt(
            providerID: p.agent, profileID: p.id, plannedWindowID: window.id,
            prompt: prompt, projectPath: project, runAt: date)
        try await database.writer.write { db in
            try GRDBPlannedWindowRepository.assertNoOverlap(window, db: db)
            try PlannedWindowRecord(from: window).insert(db)
            try ScheduledPromptRecord(from: scheduled).insert(db)
        }
    }

    public func scheduleStatus(_ p: AgentProfile) async throws -> [ScheduledPrompt] {
        try await database.writer.read { db in
            try ScheduledPromptRecord.fetchAll(
                db,
                sql: """
                    SELECT * FROM scheduled_prompts WHERE profile_id=?
                    ORDER BY CASE WHEN status='scheduled' THEN 0 ELSE 1 END,run_at DESC LIMIT 20
                    """, arguments: [p.id]
            ).map { try $0.toScheduledPrompt() }
        }
    }
}
