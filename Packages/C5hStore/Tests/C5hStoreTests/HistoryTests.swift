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

    private let transcript = """
        {"timestamp":"2026-01-02T03:04:05.000Z","sessionId":"a","uuid":"1","cwd":"/demo","type":"user","message":{"role":"user","content":"private fixture"}}
        {"timestamp":"2026-01-02T03:04:06Z","sessionId":"a","uuid":"2","type":"assistant","message":{"id":"m1","role":"assistant","model":"test","usage":{"input_tokens":10,"output_tokens":5,"cache_read_input_tokens":3},"content":[{"type":"text","text":"ok"},{"type":"tool_use","id":"t","name":"Read","input":{"path":"example"}}]}}
        {"timestamp":"2026-01-02T03:04:07Z","sessionId":"a","type":"assistant","message":{"id":"m1","role":"assistant","model":"test","usage":{"input_tokens":10,"output_tokens":5,"cache_read_input_tokens":3},"content":[{"type":"thinking","thinking":"hidden"}]}}
        """ + "\n"

    @Test func archiveAndForget() async throws {
        let f = try await Fixture()
        try Data(transcript.utf8).write(to: f.file)
        let store = f.store
        let query = HistoryFilter()
        #expect(try await store.preview(f.profile).files == 1)
        try await store.scan(f.profile)
        #expect(try await store.sessions(query).isEmpty)
        try await f.enable()
        try await store.scan(f.profile)
        try await store.scan(f.profile, full: true)
        let sessions = try await store.sessions(query, search: "PRIVATE")
        #expect(sessions.count == 1)
        #expect(sessions.first?.tokens == 18)
        #expect(sessions.first?.account == nil)
        #expect(try await store.sessions(query, search: "hidden").isEmpty)
        let bytes = try await f.db.writer.read { db in try Data.fetchAll(db, sql: "SELECT payload FROM archive_content")
        }
        #expect(!bytes.isEmpty && !bytes.contains { $0.range(of: Data("private fixture".utf8)) != nil })
        let profile = try await store.bind(f.profile, key: "test-id")
        try await store.assign(query, to: profile)
        #expect(try await store.sessions(query).first?.attribution == "Assigned")
        let path = f.home.appendingPathComponent("export")
        let exported = try await store.export(query, to: path, format: .encrypted)
        let key = try #require(exported.flatMap { Data(base64Encoded: $0) })
        let rows = try JSONDecoder().decode([Data].self, from: Data(contentsOf: path))
        #expect(rows.count == sessions.first?.count)
        for row in rows { _ = try AES.GCM.open(AES.GCM.SealedBox(combined: row), using: SymmetricKey(data: key)) }
        try FileManager.default.removeItem(at: f.file)
        try await store.scan(profile)
        #expect(try await store.items(query).contains { $0.text == "private fixture" })
        try await store.delete(query)
        try Data(transcript.utf8).write(to: f.file)
        try await store.setPolicy(try await store.policy())
        try await store.scan(profile)
        #expect(try await store.sessions(query).isEmpty)
    }

    @Test func policiesAndPartialWrites() async throws {
        let f = try await Fixture()
        var policy = CollectionPolicy()
        policy.enabled = true
        policy.categories = [.prompt]
        try await f.store.setPolicy(policy)
        try Data(transcript.utf8.prefix(33)).write(to: f.file)
        try await f.store.scan(f.profile)
        #expect(try await f.store.sessions(.init()).isEmpty)
        try Data(transcript.utf8).write(to: f.file)
        try await f.store.scan(f.profile)
        let results = try await f.store.items(.init())
        #expect(results.map(\.text) == ["private fixture"])
        policy.exclusions = ["/demo"]
        try await f.store.setPolicy(policy, scope: f.profile.id)
        try Data(transcript.replacingOccurrences(of: "a\"", with: "b\"").utf8).write(to: f.file)
        try await f.store.scan(f.profile)
        #expect(try await f.store.items(.init()).count == 1)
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
    @Test func sourceRetentionAndCategoryDeletion() async throws {
        let f = try await Fixture()
        try await f.enable()
        let input =
            transcript + """
                {"timestamp":"2026-03-01T04:05:06Z","sessionId":"a","type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"query","name":"mcp__test","input":{"text":"confidential"}}]}}
                {"timestamp":"2026-03-01T04:05:07Z","sessionId":"a","type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"query","content":"secret result"}]}}
                """
        try Data(input.utf8).write(to: f.file)
        try await f.store.scan(f.profile)
        var query = HistoryFilter()
        query.category = HistoryCategory.extensions.rawValue
        #expect(try await f.store.items(query).count == 2)
        try await f.store.delete(query)
        try await f.store.scan(f.profile)
        #expect(try await f.store.items(query).isEmpty)
        #expect(try await f.store.sessions(.init(), search: "secret result").isEmpty)
        let id = try #require(try await f.store.sessions(.init()).first?.id)
        #expect(try await f.store.original(id)?.lastPathComponent == "test.jsonl")
        var policy = try await f.store.policy()
        policy.preserve = false
        try await f.store.setPolicy(policy)
        try await f.store.scan(f.profile)
        try FileManager.default.removeItem(at: f.file)
        try await f.store.scan(f.profile)
        #expect(try await f.store.sessions(.init()).isEmpty)
    }

    @Test func disablingPromptHistoryDoesNotCountAsDeletingItsFile() async throws {
        let f = try await Fixture()
        var policy = CollectionPolicy()
        policy.enabled = true
        policy.preserve = false
        try await f.store.setPolicy(policy)
        let history = URL(fileURLWithPath: f.profile.root).appendingPathComponent("history.jsonl")
        try Data(#"{"sessionId":"a","timestamp":1783432000000,"display":"retain this"}"#.utf8).write(to: history)
        try await f.store.scan(f.profile)
        #expect(try await f.store.items(.init()).first?.text == "retain this")
        policy.categories.remove(.prompt)
        try await f.store.setPolicy(policy)
        try await f.store.scan(f.profile)
        #expect(try await f.store.items(.init()).first?.text == "retain this")
    }

    @Test func disabledGlobalCollectionWins() async throws {
        let f = try await Fixture()
        var policy = CollectionPolicy()
        policy.enabled = true
        policy.passiveClaude = true
        try await f.store.setPolicy(policy, scope: f.profile.id)
        let payload = Data(
            #"{"session_id":"abc","cost":{"total_cost_usd":2.5,"unrelated":"do not capture"},"context_window":{"context_window_size":200000}}"#
                .utf8)
        try await f.store.captureClaude(payload, profileID: f.profile.id)
        #expect(try await f.store.items(.init()).isEmpty)
        try await f.enable()
        try await f.store.captureClaude(payload, profileID: f.profile.id)
        try await f.store.captureClaude(payload, profileID: f.profile.id)
        #expect(try await f.store.items(.init()).count == 2)
        #expect(try await f.store.sessions(.init(), search: "do not capture").isEmpty)
        policy.categories.remove(.limits)
        try await f.store.setPolicy(policy)
        #expect(await GRDBAppSettingsRepository(database: f.db).permitsQuota(.claude) == false)
    }

    @Test func codexFallbackRespectsCategories() async throws {
        let f = try await Fixture(.codex)
        var policy = CollectionPolicy()
        policy.enabled = true
        policy.categories.remove(.prompt)
        try await f.store.setPolicy(policy)
        let payload = Data(
            #"{"thread":{"id":"a","createdAt":1783432000,"turns":[{"items":[{"id":"a","type":"userMessage","content":[{"type":"text","text":"do not store"}]},{"id":"b","type":"agentMessage","text":"test response"}]}]}}"#
                .utf8)
        try await f.store.archiveThread(payload, profile: f.profile, policy: policy, source: "test")
        let records = try await f.store.items(.init())
        #expect(records.count == 1)
        #expect(records.first?.text?.contains("test response") == true)
        #expect(try await f.store.sessions(.init(), search: "do not store").isEmpty)
    }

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
    @Test func telemetryIsSupplementalAndOptIn() async throws {
        let f = try await Fixture()
        try await f.enable()
        let input = Data(
            """
            {"resourceMetrics":[{"scopeMetrics":[{"metrics":[{"name":"claude_code.token.usage",
            "sum":{"dataPoints":[{"attributes":[{"key":"session.id","value":{"stringValue":"example"}},
            {"key":"user.email","value":{"stringValue":"must not persist"}}],
            "timeUnixNano":"1783432000000000000","asInt":"123"}]}}]}]}]}
            """.utf8)
        try await f.store.telemetry(input, profileID: f.profile.id)
        #expect(try await f.store.items(.init()).isEmpty)
        var policy = try await f.store.policy()
        policy.telemetryID = UUID()
        try await f.store.setPolicy(policy, scope: f.profile.id)
        try await f.store.telemetry(input, profileID: f.profile.id)
        let event = try #require(try await f.store.items(.init()).first)
        #expect(event.text?.contains("123") == true)
        #expect(event.text?.contains("must not persist") == false)
        #expect(event.total == nil)
    }

    @Test func resumingAfterRestartAndExcludingOtherProjects() async throws {
        let f = try await Fixture()
        try await f.enable()
        let data = Data(transcript.utf8)
        let first = try #require(data.firstIndex(of: 10))
        try data.prefix(first + 1).write(to: f.file)
        try await f.store.scan(f.profile)
        let continuation = try FileHandle(forWritingTo: f.file)
        try continuation.seekToEnd()
        try continuation.write(contentsOf: data.dropFirst(first + 1))
        try continuation.close()
        try await f.store.scan(f.profile, live: true)
        #expect(try await f.store.sessions(.init()).first?.tokens == 18)
        var policy = try await f.store.policy()
        policy.exclusions = ["/demo"]
        try await f.store.setPolicy(policy)
        let extra = transcript.replacingOccurrences(of: "private fixture", with: "excluded prompt")
            .replacingOccurrences(of: "\"1\"", with: "\"new\"")
        try Data(extra.utf8).write(to: f.file)
        try await f.store.scan(f.profile)
        #expect(try await f.store.sessions(.init(), search: "excluded prompt").isEmpty)
    }
}

extension HistoryTests {
    @Test func archiveAttachmentAndCategoryGates() async throws {
        let f = try await Fixture()
        try await f.enable()
        let input = """
            {"timestamp":"2026-01-02T03:04:05Z","sessionId":"a","uuid":"1","cwd":"/demo","type":"user","message":{"role":"user","content":[{"type":"image","source":{"type":"base64","data":"YWJj"}}]}}
            """
        try Data(input.utf8).write(to: f.file)
        try await f.store.scan(f.profile)
        var filter = HistoryFilter()
        filter.category = HistoryCategory.attachment.rawValue
        let image = try #require(try await f.store.items(filter).first)
        #expect(image.base64 == "YWJj")
        #expect(image.text == nil)
        #expect(try await f.store.sessions(filter).first?.tokens == nil)
        try await f.store.delete(filter)
        try await f.store.scan(f.profile)
        #expect(try await f.store.items(filter).isEmpty)
    }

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
