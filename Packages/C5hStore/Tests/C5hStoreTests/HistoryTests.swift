import C5hCore
import CryptoKit
import Foundation
import GRDB
import Testing

@testable import C5hStore

@Suite("Local agent history")
struct HistoryTests {
    private final class Fixture {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store: HistoryStore
        let db: C5hStore.Database
        let profile: AgentProfile
        let file: URL

        init(_ agent: ProviderID = .claude) async throws {
            db = try C5hStore.Database.inMemory()
            try await Seed.runIfNeeded(database: db)
            let root = home.appendingPathComponent("config")
            file = root.appendingPathComponent(
                agent == .claude ? "projects/demo/test.jsonl" : "sessions/2026/test.jsonl")
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            store = HistoryStore(
                db, directory: home.appendingPathComponent("archive"), key: SymmetricKey(size: .bits256))
            profile = AgentProfile(agent: agent, root: root.path, label: "Test")
            try await store.save(profile)
        }
        func enable() async throws {
            var policy = CollectionPolicy()
            policy.enabled = true
            try await store.setPolicy(policy)
        }
        deinit { try? FileManager.default.removeItem(at: home) }
    }

    @Test func scheduledProfileCannotSwitch() async throws {
        let f = try await Fixture()
        let cli = f.home.appendingPathComponent("claude")
        let script = """
            #!/bin/sh
            if [ "$1" = auth ]; then
              echo '{"loggedIn":true,"email":"test@example.com","orgId":"example"}'
            else
              echo "$CLAUDE_CONFIG_DIR" > "$CLAUDE_CONFIG_DIR/result"
            fi
            """
        try script.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        try await GRDBAppSettingsRepository(database: f.db).set(AppSettingsKeys.cliPath(for: .claude), value: cli.path)
        let p = try await f.store.verify(f.profile)
        let repo = GRDBScheduledPromptRepository(database: f.db)
        let window = PlannedWindow(providerID: p.agent, profileID: p.id, startAt: Date(), status: .scheduled)
        try await GRDBPlannedWindowRepository(database: f.db).create(window)
        let prompt = ScheduledPrompt(
            providerID: p.agent, profileID: p.id, plannedWindowID: window.id, prompt: "test", runAt: window.startAt)
        try await repo.create(prompt)
        let saved = try #require(try await repo.fetch(id: prompt.id))
        #expect(saved.profileID == p.id)
        let runner = CommandRunner(
            logWriter: DiskLogWriter(baseDirectory: f.home), protectPrompts: true,
            onStart: { _ in }, onComplete: { _ in })
        let windows = GRDBActualWindow5hRepository(database: try await f.store.usageDatabase(p))
        var active = ActualWindow5h(
            providerID: .claude, startAt: Date().addingTimeInterval(-30),
            source: .detectedFromUsage, confidence: .exact, accountKey: "different-login")
        try await windows.create(active)
        let run = try await f.store.trigger(saved, runner: runner)
        #expect(run.status == .succeeded && run.profileID == p.id && run.stdoutPath == nil)
        let output = URL(fileURLWithPath: p.root).appendingPathComponent("result")
        #expect(try String(contentsOf: output, encoding: .utf8) == p.root + "\n")
        try FileManager.default.removeItem(at: output)
        try script.replacingOccurrences(of: "test@example.com", with: "changed@example.com").write(
            to: cli, atomically: false, encoding: .utf8)
        await #expect(throws: ArchiveError.self) { try await f.store.trigger(saved, runner: runner) }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        try script.write(to: cli, atomically: false, encoding: .utf8)
        active.accountKey = p.identity
        try await windows.update(active)
        await #expect(throws: C5hError.self) { try await f.store.trigger(saved, runner: runner) }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }
}

extension HistoryTests {
    @Test func concurrentProfilesHaveSeparateWindows() async throws {
        let f = try await Fixture()
        let repo = GRDBPlannedWindowRepository(database: f.db)
        let date = Date()
        let a = PlannedWindow(providerID: .claude, profileID: "a", startAt: date, status: .scheduled)
        let b = PlannedWindow(providerID: .claude, profileID: "b", startAt: date, status: .scheduled)
        try await repo.create(a)
        try await repo.create(b)
        let conflict = PlannedWindow(providerID: .claude, profileID: "a", startAt: date, status: .scheduled)
        await #expect(throws: C5hError.self) { try await repo.create(conflict) }
        #expect(try await repo.fetchAll().count == 2)
    }
}

extension HistoryTests {
    @Test func verifiedLoginDoesNotAutomaticallyOwnLegacySchedules() async throws {
        let f = try await Fixture()
        try await f.store.prepare()
        let repo = GRDBScheduledPromptRepository(database: f.db)
        let prompt = ScheduledPrompt(providerID: .claude, prompt: "old", runAt: Date().addingTimeInterval(3600))
        try await repo.create(prompt)
        let verified = try await f.store.bind(.standard(.claude), key: "new")
        #expect(try await f.store.pending(.claude) == 1)
        #expect(try await repo.fetch(id: prompt.id)?.profileID == nil)
        try await f.store.assignLegacy(verified)
        #expect(try await repo.fetch(id: prompt.id)?.profileID == verified.id)
    }
}
