import Foundation
import Testing
@testable import C5hCore
@testable import C5hStore

@Suite("UsageCheckGate factory")
struct UsageCheckGateFactoryTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("Pending planned windows must overlap now when idle checking is disabled")
    func pendingPlannedWindowsMustOverlapNow() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        let plannedRepo = GRDBPlannedWindowRepository(database: db)
        let actualRepo = GRDBActualWindow5hRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: false)

        try await plannedRepo.create(PlannedWindow(
            providerID: .claude,
            startAt: now.addingTimeInterval(-10 * 3600),
            status: .scheduled
        ))
        try await plannedRepo.create(PlannedWindow(
            providerID: .claude,
            startAt: now.addingTimeInterval(10 * 3600),
            status: .scheduled
        ))

        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: actualRepo,
            plannedWindowRepository: plannedRepo,
            usageSnapshotRepository: GRDBUsageSnapshotRepository(database: db),
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: Self.emptyDetector()
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)

        try await plannedRepo.create(PlannedWindow(
            providerID: .claude,
            startAt: now.addingTimeInterval(-60),
            status: .scheduled
        ))
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("Pending planned lookup uses a targeted overlap query")
    func pendingPlannedLookupUsesTargetedQuery() async throws {
        let plannedRepo = RecordingPlannedWindowRepository(windows: [
            PlannedWindow(
                providerID: .claude,
                startAt: now.addingTimeInterval(-60),
                status: .scheduled
            )
        ])
        let gate = UsageCheckGate.make(
            appSettings: StaticAppSettingsRepository(idleCheckEnabled: false),
            actual5hRepository: EmptyActualWindow5hRepository(),
            plannedWindowRepository: plannedRepo,
            usageSnapshotRepository: EmptyUsageSnapshotRepository(),
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: Self.emptyDetector()
        )

        #expect(await gate.shouldCheck(providerID: .claude, now: now))

        let intervals = await plannedRepo.fetchWindowIntervals()
        #expect(intervals.count == 1)
        #expect(intervals.first?.start == now)
        #expect(intervals.first?.duration == 1)
        #expect(await plannedRepo.fetchAllCallCount() == 0)
    }

    @Test("Claude with idle checking on probes only after fresh local activity")
    func claudeIdleOnRequiresFreshLocalActivity() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: true)
        let projects = try makeProjectsDirectory()
        defer { removeDirectory(projects) }

        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: GRDBActualWindow5hRepository(database: db),
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: GRDBUsageSnapshotRepository(database: db),
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: ClaudeLocalActivityDetector(
                projectsDirectory: projects,
                excludedProjectPaths: []
            )
        )

        // Regression test for 24/7 window chaining: idle setting alone must
        // not open the gate for Claude's quota-consuming probe.
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)

        try makeTranscript(
            in: projects,
            project: "-Users-m-Some-Project",
            name: "session.jsonl",
            modifiedAt: now.addingTimeInterval(-60)
        )
        // Recursive transcript walks follow the configured/default 5-minute
        // usage cadence rather than the helper's 30-second gate cadence.
        #expect(await gate.shouldCheck(
            providerID: .claude,
            now: now.addingTimeInterval(300)
        ))
    }

    @Test("Claude transcript rescans use the stored provider refresh interval")
    func claudeTranscriptRescanUsesStoredRefreshInterval() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: true)
        try await settings.set(
            AppSettingsKeys.usageRefreshIntervalSeconds(for: .claude),
            value: 60
        )
        let projects = try makeProjectsDirectory()
        defer { removeDirectory(projects) }
        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: GRDBActualWindow5hRepository(database: db),
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: GRDBUsageSnapshotRepository(database: db),
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: ClaudeLocalActivityDetector(
                projectsDirectory: projects,
                excludedProjectPaths: []
            )
        )

        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
        try makeTranscript(
            in: projects,
            project: "-Users-m-Some-Project",
            name: "session.jsonl",
            modifiedAt: now.addingTimeInterval(-1)
        )
        #expect(await gate.shouldCheck(
            providerID: .claude,
            now: now.addingTimeInterval(59)
        ) == false)
        #expect(await gate.shouldCheck(
            providerID: .claude,
            now: now.addingTimeInterval(60)
        ))
    }

    @Test("Claude ignores local activity older than the last recorded window end")
    func claudeIgnoresActivityOlderThanRecordedWindowEnd() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: true)
        let actualRepo = GRDBActualWindow5hRepository(database: db)
        let projects = try makeProjectsDirectory()
        defer { removeDirectory(projects) }

        // A recorded window that ended 10 minutes ago (within the lookback).
        let windowEnd = now.addingTimeInterval(-600)
        try await actualRepo.create(ActualWindow5h(
            providerID: .claude,
            startAt: windowEnd.addingTimeInterval(-5 * 3600),
            source: .detectedFromUsage,
            confidence: .estimated
        ))

        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: actualRepo,
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: GRDBUsageSnapshotRepository(database: db),
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: ClaudeLocalActivityDetector(
                projectsDirectory: projects,
                excludedProjectPaths: []
            )
        )

        // Activity from inside the closed window must not reopen probing.
        try makeTranscript(
            in: projects,
            project: "-Users-m-Some-Project",
            name: "inside-window.jsonl",
            modifiedAt: windowEnd.addingTimeInterval(-60)
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)

        // Activity after the window end means a new window is open.
        try makeTranscript(
            in: projects,
            project: "-Users-m-Some-Project",
            name: "after-window.jsonl",
            modifiedAt: windowEnd.addingTimeInterval(60)
        )
        #expect(await gate.shouldCheck(
            providerID: .claude,
            now: now.addingTimeInterval(300)
        ))
    }

    @Test("Another account's expired window still retires transcripts written inside it")
    func otherAccountsExpiredWindowRetiresTranscripts() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: true)
        let actualRepo = GRDBActualWindow5hRepository(database: db)
        let snapshotRepo = GRDBUsageSnapshotRepository(database: db)
        let projects = try makeProjectsDirectory()
        defer { removeDirectory(projects) }

        // Account A's window ended 10 minutes ago; B is now the current login,
        // with a long-expired window of its own.
        let windowEnd = now.addingTimeInterval(-600)
        try await actualRepo.create(ActualWindow5h(
            providerID: .claude,
            startAt: windowEnd.addingTimeInterval(-5 * 3600),
            source: .detectedFromUsage,
            confidence: .estimated,
            accountKey: "A"
        ))
        var current = makeSnapshot(
            capturedAt: now.addingTimeInterval(-300),
            windowEndsAt: now.addingTimeInterval(-3000)
        )
        current.accountKey = "B"
        try await snapshotRepo.create(current)

        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: actualRepo,
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: snapshotRepo,
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: ClaudeLocalActivityDetector(
                projectsDirectory: projects,
                excludedProjectPaths: []
            )
        )

        // Transcripts carry no account, so activity from inside A's window
        // must not read as B opening a new one.
        try makeTranscript(
            in: projects,
            project: "-Users-m-Some-Project",
            name: "inside-other-account-window.jsonl",
            modifiedAt: windowEnd.addingTimeInterval(-60)
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
    }

    @Test("Claude ignores local activity older than the lookback")
    func claudeIgnoresActivityOlderThanLookback() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: true)
        let projects = try makeProjectsDirectory()
        defer { removeDirectory(projects) }

        // Default refresh interval is 300s, so the lookback floor is 900s.
        try makeTranscript(
            in: projects,
            project: "-Users-m-Some-Project",
            name: "stale.jsonl",
            modifiedAt: now.addingTimeInterval(-1000)
        )

        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: GRDBActualWindow5hRepository(database: db),
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: GRDBUsageSnapshotRepository(database: db),
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: ClaudeLocalActivityDetector(
                projectsDirectory: projects,
                excludedProjectPaths: []
            )
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
    }

    @Test("Codex with idle checking on never consults the local activity detector")
    func codexIdleOnDoesNotTouchDetector() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .codex), value: true)

        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: GRDBActualWindow5hRepository(database: db),
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: GRDBUsageSnapshotRepository(database: db),
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: Self.emptyDetector()
        )
        #expect(await gate.shouldCheck(providerID: .codex, now: now))
    }

    @Test("A retained legacy Codex weekly row does not count as an active 5h window")
    func legacyCodexWeeklyRowDoesNotOpenGate() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .codex), value: false)
        let actualRepo = GRDBActualWindow5hRepository(database: db)
        try await actualRepo.create(ActualWindow5h(
            providerID: .codex,
            startAt: now.addingTimeInterval(-24 * 3600),
            durationSeconds: 7 * 24 * 3600,
            source: .detectedFromUsage,
            confidence: .estimated
        ))

        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: actualRepo,
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: GRDBUsageSnapshotRepository(database: db),
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: Self.emptyDetector()
        )

        #expect(await gate.shouldCheck(providerID: .codex, now: now) == false)
    }

    @Test("A Claude window ending within the probe margin is not active; a Codex one is")
    func claudeWindowEndingWithinMarginIsNotActive() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: false)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .codex), value: false)
        let actualRepo = GRDBActualWindow5hRepository(database: db)

        // Both windows end 30s from now, inside the 90s consuming-probe margin.
        for providerID in [ProviderID.claude, .codex] {
            try await actualRepo.create(ActualWindow5h(
                providerID: providerID,
                startAt: now.addingTimeInterval(30 - 5 * 3600),
                source: .detectedFromUsage,
                confidence: .estimated
            ))
        }

        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: actualRepo,
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: GRDBUsageSnapshotRepository(database: db),
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: Self.emptyDetector()
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
        #expect(await gate.shouldCheck(providerID: .codex, now: now))
    }

    @Test("A Claude window ending exactly at the probe margin is not active")
    func claudeWindowAtMarginBoundaryIsNotActive() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: true)
        let actualRepo = GRDBActualWindow5hRepository(database: db)
        let projects = try makeProjectsDirectory()
        defer { removeDirectory(projects) }
        try makeTranscript(
            in: projects,
            project: "-Users-m-Some-Project",
            name: "fresh.jsonl",
            modifiedAt: now.addingTimeInterval(-60)
        )
        var window = ActualWindow5h(
            providerID: .claude,
            startAt: now.addingTimeInterval(
                UsageCheckGate.consumingProbeEndMargin - 5 * 3600
            ),
            source: .detectedFromUsage,
            confidence: .estimated
        )
        try await actualRepo.create(window)

        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: actualRepo,
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: GRDBUsageSnapshotRepository(database: db),
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: ClaudeLocalActivityDetector(
                projectsDirectory: projects,
                excludedProjectPaths: []
            )
        )

        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)

        window.startAt = window.startAt.addingTimeInterval(1)
        try await actualRepo.update(window)
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("Claude is believed active from the latest snapshot's window end")
    func claudeBelievedActiveFromLatestSnapshot() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: false)
        let snapshotRepo = GRDBUsageSnapshotRepository(database: db)

        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: GRDBActualWindow5hRepository(database: db),
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: snapshotRepo,
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: Self.emptyDetector()
        )

        // A window whose usage rounds to 0% never produced a recorded row, but
        // the snapshot still reports its end an hour out: believed open.
        try await snapshotRepo.create(makeSnapshot(
            capturedAt: now.addingTimeInterval(-300),
            windowEndsAt: now.addingTimeInterval(3600)
        ))
        #expect(await gate.shouldCheck(providerID: .claude, now: now))

        // A newer snapshot whose window end falls inside the probe margin must
        // not count as active.
        try await snapshotRepo.create(makeSnapshot(
            capturedAt: now.addingTimeInterval(-60),
            windowEndsAt: now.addingTimeInterval(30)
        ))
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)

        // Equality is still inside the unsafe margin; only a reset strictly
        // beyond the boundary counts as believed active.
        try await snapshotRepo.create(makeSnapshot(
            capturedAt: now.addingTimeInterval(-59),
            windowEndsAt: now.addingTimeInterval(UsageCheckGate.consumingProbeEndMargin)
        ))
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)

        try await snapshotRepo.create(makeSnapshot(
            capturedAt: now.addingTimeInterval(-58),
            windowEndsAt: now.addingTimeInterval(
                UsageCheckGate.consumingProbeEndMargin + 1
            )
        ))
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("A local-activity window lookup error fails closed")
    func localActivityWindowLookupErrorFailsClosed() async throws {
        let projects = try makeProjectsDirectory()
        defer { removeDirectory(projects) }
        try makeTranscript(
            in: projects,
            project: "-Users-m-Some-Project",
            name: "fresh.jsonl",
            modifiedAt: now.addingTimeInterval(-60)
        )
        let gate = UsageCheckGate.make(
            appSettings: StaticAppSettingsRepository(idleCheckEnabled: true),
            actual5hRepository: ThrowingActualWindow5hRepository(),
            plannedWindowRepository: RecordingPlannedWindowRepository(windows: []),
            usageSnapshotRepository: EmptyUsageSnapshotRepository(),
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: ClaudeLocalActivityDetector(
                projectsDirectory: projects,
                excludedProjectPaths: []
            )
        )

        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
    }

    @Test("An expiring snapshot window suppresses Claude even with fresh local activity")
    func expiringSnapshotSuppressesClaudeDespiteLocalActivity() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: true)
        let snapshotRepo = GRDBUsageSnapshotRepository(database: db)
        let projects = try makeProjectsDirectory()
        defer { removeDirectory(projects) }

        // Fresh local activity that, without the expiring-window guard, would
        // re-open probing in the window's final margin.
        try makeTranscript(
            in: projects,
            project: "-Users-m-Some-Project",
            name: "fresh.jsonl",
            modifiedAt: now.addingTimeInterval(-60)
        )
        // Latest snapshot's window ends 30s out: inside the 90s probe margin, so
        // it is neither active nor believed-active. The probe must stay closed
        // even though local activity exists.
        try await snapshotRepo.create(makeSnapshot(
            capturedAt: now.addingTimeInterval(-60),
            windowEndsAt: now.addingTimeInterval(30)
        ))

        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: GRDBActualWindow5hRepository(database: db),
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: snapshotRepo,
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: ClaudeLocalActivityDetector(
                projectsDirectory: projects,
                excludedProjectPaths: []
            )
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)

        // Once the reported window has fully expired, its boundary retires
        // activity written inside that snapshot-only window.
        try await snapshotRepo.create(makeSnapshot(
            capturedAt: now.addingTimeInterval(-30),
            windowEndsAt: now.addingTimeInterval(-1)
        ))
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)

        // Activity after the expired boundary is evidence of a new window.
        try makeTranscript(
            in: projects,
            project: "-Users-m-Some-Project",
            name: "after-expiry.jsonl",
            modifiedAt: now.addingTimeInterval(60)
        )
        #expect(await gate.shouldCheck(
            providerID: .claude,
            now: now.addingTimeInterval(300)
        ))
    }

    @Test("The probe margin does not open the gate before a window starts")
    func endMarginDoesNotRelaxTheWindowStartBound() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: false)
        let actualRepo = GRDBActualWindow5hRepository(database: db)

        // Starts 60s from now: inside the 90s end margin, but not yet open.
        try await actualRepo.upsertByEndAt(ActualWindow5h(
            providerID: .claude,
            startAt: now.addingTimeInterval(60),
            source: .c5hTriggered,
            confidence: .exact
        ), tolerance: 0)

        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: actualRepo,
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: EmptyUsageSnapshotRepository(),
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: Self.emptyDetector()
        )

        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
        // Once the window has actually opened, the gate allows the probe.
        #expect(await gate.shouldCheck(
            providerID: .claude,
            now: now.addingTimeInterval(60)
        ))
    }

    @Test("A window starting exactly at now counts as active")
    func windowStartingExactlyAtNowIsActive() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .codex), value: false)
        let actualRepo = GRDBActualWindow5hRepository(database: db)

        try await actualRepo.upsertByEndAt(ActualWindow5h(
            providerID: .codex,
            startAt: now,
            source: .detectedFromUsage,
            confidence: .estimated
        ), tolerance: 0)

        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: actualRepo,
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: EmptyUsageSnapshotRepository(),
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: Self.emptyDetector()
        )

        // Codex is read-only, so checkDate == now: the lookup interval must
        // still have width, or the repository's strict overlap predicate
        // (`start_at < interval.end`) drops the row.
        #expect(await gate.shouldCheck(providerID: .codex, now: now))
    }

    @Test("An undecodable newest snapshot falls back to the previous boundary")
    func undecodableNewestSnapshotFallsBackToPreviousBoundary() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: true)
        let snapshotRepo = GRDBUsageSnapshotRepository(database: db)
        let projects = try makeProjectsDirectory()
        defer { removeDirectory(projects) }

        // A window that expired 10 minutes ago, then an undecodable newer row.
        // The expired boundary must survive, so a transcript written inside the
        // old window cannot re-arm the quota-consuming probe.
        let expiredEnd = now.addingTimeInterval(-600)
        try await snapshotRepo.create(makeSnapshot(
            capturedAt: now.addingTimeInterval(-900),
            windowEndsAt: expiredEnd
        ))
        try await snapshotRepo.create(UsageSnapshot(
            providerID: .claude,
            capturedAt: now.addingTimeInterval(-30),
            rawJSON: "{}",
            normalizedJSON: "not-json"
        ))
        try makeTranscript(
            in: projects,
            project: "-Users-m-Some-Project",
            name: "inside-old-window.jsonl",
            modifiedAt: expiredEnd.addingTimeInterval(-60)
        )

        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: GRDBActualWindow5hRepository(database: db),
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: snapshotRepo,
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: ClaudeLocalActivityDetector(
                projectsDirectory: projects,
                excludedProjectPaths: []
            )
        )

        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
    }

    @Test("A malformed snapshot does not suppress valid local activity")
    func malformedSnapshotDoesNotSuppressLocalActivity() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: true)
        let snapshotRepo = GRDBUsageSnapshotRepository(database: db)
        let projects = try makeProjectsDirectory()
        defer { removeDirectory(projects) }

        try await snapshotRepo.create(UsageSnapshot(
            providerID: .claude,
            capturedAt: now.addingTimeInterval(-30),
            rawJSON: "{}",
            normalizedJSON: "not-json"
        ))
        try makeTranscript(
            in: projects,
            project: "-Users-m-Some-Project",
            name: "fresh.jsonl",
            modifiedAt: now.addingTimeInterval(-60)
        )

        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: GRDBActualWindow5hRepository(database: db),
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: snapshotRepo,
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: ClaudeLocalActivityDetector(
                projectsDirectory: projects,
                excludedProjectPaths: []
            )
        )

        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("A snapshot read failure fails local activity closed")
    func snapshotReadFailureFailsLocalActivityClosed() async throws {
        let projects = try makeProjectsDirectory()
        defer { removeDirectory(projects) }
        try makeTranscript(
            in: projects,
            project: "-Users-m-Some-Project",
            name: "fresh.jsonl",
            modifiedAt: now.addingTimeInterval(-60)
        )
        let gate = UsageCheckGate.make(
            appSettings: StaticAppSettingsRepository(idleCheckEnabled: true),
            actual5hRepository: EmptyActualWindow5hRepository(),
            plannedWindowRepository: RecordingPlannedWindowRepository(windows: []),
            usageSnapshotRepository: ThrowingUsageSnapshotRepository(),
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: ClaudeLocalActivityDetector(
                projectsDirectory: projects,
                excludedProjectPaths: []
            )
        )

        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
    }

    @Test("An upcoming planned window suppresses Claude probing despite strong evidence")
    func upcomingPlannedWindowWithinHorizonSuppressesClaude() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: true)
        let plannedRepo = GRDBPlannedWindowRepository(database: db)
        let snapshotRepo = GRDBUsageSnapshotRepository(database: db)
        let projects = try makeProjectsDirectory()
        defer { removeDirectory(projects) }

        // Strongest pro-probe evidence: fresh local activity AND a snapshot
        // that believes a window is open.
        try makeTranscript(
            in: projects,
            project: "-Users-m-Some-Project",
            name: "fresh.jsonl",
            modifiedAt: now.addingTimeInterval(-60)
        )
        try await snapshotRepo.create(makeSnapshot(
            capturedAt: now.addingTimeInterval(-300),
            windowEndsAt: now.addingTimeInterval(3600)
        ))

        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: GRDBActualWindow5hRepository(database: db),
            plannedWindowRepository: plannedRepo,
            usageSnapshotRepository: snapshotRepo,
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: ClaudeLocalActivityDetector(
                projectsDirectory: projects,
                excludedProjectPaths: []
            )
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now))

        // A planned window 2h out puts us inside the quiet period.
        try await plannedRepo.create(PlannedWindow(
            providerID: .claude,
            startAt: now.addingTimeInterval(2 * 3600),
            status: .scheduled
        ))
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
    }

    @Test("A planned window at the horizon boundary does not suppress")
    func plannedWindowAtHorizonBoundaryDoesNotSuppress() async throws {
        // Exactly at the horizon: the overlap query is half-open on start_at,
        // so this window is outside the quiet period and the believed-active
        // snapshot keeps the gate open.
        let gate = try await makeQuietPeriodGate(
            plannedWindow: PlannedWindow(
                providerID: .claude,
                startAt: now.addingTimeInterval(UsageCheckGate.preWindowQuietHorizon),
                status: .scheduled
            )
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("A terminal planned window inside the horizon does not suppress")
    func terminalPlannedWindowDoesNotSuppress() async throws {
        let gate = try await makeQuietPeriodGate(
            plannedWindow: PlannedWindow(
                providerID: .claude,
                startAt: now.addingTimeInterval(2 * 3600),
                status: .cancelled
            )
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    /// Gate over one planned window plus a believed-active snapshot (window end
    /// an hour out), with idle checking off, so `shouldCheck` is true unless the
    /// quiet period suppresses it.
    private func makeQuietPeriodGate(plannedWindow: PlannedWindow) async throws -> UsageCheckGate {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: false)
        let plannedRepo = GRDBPlannedWindowRepository(database: db)
        let snapshotRepo = GRDBUsageSnapshotRepository(database: db)

        try await snapshotRepo.create(makeSnapshot(
            capturedAt: now.addingTimeInterval(-300),
            windowEndsAt: now.addingTimeInterval(3600)
        ))
        try await plannedRepo.create(plannedWindow)

        return UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: GRDBActualWindow5hRepository(database: db),
            plannedWindowRepository: plannedRepo,
            usageSnapshotRepository: snapshotRepo,
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: Self.emptyDetector()
        )
    }

    @Test("An upcoming planned window does not suppress Codex's read-only probe")
    func upcomingPlannedWindowDoesNotSuppressCodex() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .codex), value: true)
        let plannedRepo = GRDBPlannedWindowRepository(database: db)

        try await plannedRepo.create(PlannedWindow(
            providerID: .codex,
            startAt: now.addingTimeInterval(2 * 3600),
            status: .scheduled
        ))

        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: GRDBActualWindow5hRepository(database: db),
            plannedWindowRepository: plannedRepo,
            usageSnapshotRepository: GRDBUsageSnapshotRepository(database: db),
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: Self.emptyDetector()
        )
        #expect(await gate.shouldCheck(providerID: .codex, now: now))
    }

    @Test("Weekly-only Codex with idle checking off follows its open weekly window")
    func codexWeeklyOnlyFollowsWeeklyWindow() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .codex), value: false)
        let snapshotRepo = GRDBUsageSnapshotRepository(database: db)
        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: GRDBActualWindow5hRepository(database: db),
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: snapshotRepo,
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: Self.emptyDetector()
        )
        #expect(await gate.shouldCheck(providerID: .codex, now: now) == false)

        // A reading taken during a planned window shows the week in use.
        try await snapshotRepo.create(makeCodexSnapshot(
            capturedAt: now.addingTimeInterval(-300),
            weeklyUsed: 20,
            weeklyResetsAt: now.addingTimeInterval(3 * 24 * 3600)
        ))
        #expect(await gate.shouldCheck(providerID: .codex, now: now))

        // After the weekly reset an idle account reports the synthetic slot.
        try await snapshotRepo.create(makeCodexSnapshot(
            capturedAt: now.addingTimeInterval(-60),
            weeklyUsed: 0,
            weeklyResetsAt: now.addingTimeInterval(-60 + 7 * 24 * 3600)
        ))
        #expect(await gate.shouldCheck(providerID: .codex, now: now) == false)
    }

    @Test("Weekly-only Codex stops after a long pause, and a 5h plan is unchanged")
    func codexWeeklyFallbackLimits() async throws {
        let weeklyEnd = now.addingTimeInterval(3 * 24 * 3600)
        func check(_ snapshot: UsageSnapshot) async throws -> Bool {
            let db = try Database.inMemory()
            try await Seed.runIfNeeded(database: db)
            let settings = GRDBAppSettingsRepository(database: db)
            try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .codex), value: false)
            let snapshotRepo = GRDBUsageSnapshotRepository(database: db)
            try await snapshotRepo.create(snapshot)
            let gate = UsageCheckGate.make(
                appSettings: settings,
                actual5hRepository: GRDBActualWindow5hRepository(database: db),
                plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
                usageSnapshotRepository: snapshotRepo,
                currentAccountKey: Self.unexpectedLookup,
                localActivityDetector: Self.emptyDetector()
            )
            return await gate.shouldCheck(providerID: .codex, now: now)
        }

        // Older than the lookback (a pause of more than 5h).
        #expect(try await check(makeCodexSnapshot(
            capturedAt: now.addingTimeInterval(-6 * 3600),
            weeklyUsed: 20,
            weeklyResetsAt: weeklyEnd
        )) == false)

        // A plan with a 5h window keeps following its 5h windows.
        var withFiveHour = makeCodexSnapshot(
            capturedAt: now.addingTimeInterval(-300),
            weeklyUsed: 20,
            weeklyResetsAt: weeklyEnd
        )
        withFiveHour.rawJSON = #"{"rateLimits":{"primary":{"usedPercent":10,"windowDurationMins":300,"resetsAt":\#(Int(now.timeIntervalSince1970) + 3600)},"secondary":{"usedPercent":20,"windowDurationMins":10080,"resetsAt":\#(Int(weeklyEnd.timeIntervalSince1970))}}}"#
        #expect(try await check(withFiveHour) == false)

        // Codex can use an open week even beyond Claude's trust period.
        #expect(try await check(makeCodexSnapshot(
            capturedAt: now.addingTimeInterval(-2 * 3600),
            weeklyUsed: 20,
            weeklyResetsAt: weeklyEnd
        )))
    }

    private func checkWeeklyGate(
        _ db: Database,
        age: TimeInterval = 0,
        login: String? = "A",
        lookups: Int,
        expected: Bool,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        await confirmation("Login lookup", expectedCount: lookups, sourceLocation: sourceLocation) { lookup in
            let gate = UsageCheckGate.make(
                appSettings: GRDBAppSettingsRepository(database: db),
                actual5hRepository: GRDBActualWindow5hRepository(database: db),
                plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
                usageSnapshotRepository: GRDBUsageSnapshotRepository(database: db),
                currentAccountKey: { provider in
                    #expect(provider == .claude)
                    lookup()
                    return login
                },
                localActivityDetector: Self.emptyDetector()
            )
            let allowed = await gate.shouldCheck(providerID: .claude, now: now.addingTimeInterval(age))
            #expect(allowed == expected, sourceLocation: sourceLocation)
        }
    }

    @Test("Weekly-only trust expires at one hour or two refresh intervals", arguments: [true, false])
    func weeklyOnlyTrustExpires(idle: Bool) async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: idle)
        let repo = GRDBUsageSnapshotRepository(database: db)
        try await repo.create(makeClaudeWeeklyOnlySnapshot(
            capturedAt: now, weeklyUsed: 20, weeklyResetsAt: now.addingTimeInterval(86400)
        ))

        await checkWeeklyGate(db, age: 3599, lookups: 1, expected: true)
        await checkWeeklyGate(db, age: 3600, lookups: 0, expected: false)
        await checkWeeklyGate(db, age: 5400, lookups: 0, expected: false)
        try await settings.set(AppSettingsKeys.usageRefreshIntervalSeconds(for: .claude), value: 3600)
        await checkWeeklyGate(db, age: 7199, lookups: 1, expected: true)
        await checkWeeklyGate(db, age: 7200, lookups: 0, expected: false)
    }

    @Test("Only a decisive, tagged reading for the current login restores trust", arguments: [true, false])
    func weeklyOnlyLoginAndSource(idle: Bool) async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: idle)
        let repo = GRDBUsageSnapshotRepository(database: db)

        func save(age: TimeInterval, key: String?, screen: Bool = false) async throws {
            try await repo.create(makeClaudeWeeklyOnlySnapshot(
                capturedAt: now.addingTimeInterval(-age), weeklyUsed: 20,
                weeklyResetsAt: now.addingTimeInterval(86400), accountKey: key, screen: screen
            ))
        }

        // A recent partial screen cannot renew stale evidence.
        try await save(age: 4000, key: "A")
        try await save(age: 600, key: "A", screen: true)
        await checkWeeklyGate(db, login: "A", lookups: 0, expected: false)

        try await save(age: 500, key: "A")
        try await save(age: 450, key: "A", screen: true)
        await checkWeeklyGate(db, login: "A", lookups: 1, expected: true)
        await checkWeeklyGate(db, login: "B", lookups: 1, expected: false)
        await checkWeeklyGate(db, login: nil, lookups: 1, expected: false)

        // A decisive untagged row blocks fallback to A. A screen tagged B
        // also cannot borrow A's plan, even if the CLI has switched back.
        try await save(age: 400, key: nil)
        await checkWeeklyGate(db, login: "A", lookups: 0, expected: false)
        try await save(age: 350, key: "A")
        try await save(age: 300, key: "B", screen: true)
        await checkWeeklyGate(db, login: "A", lookups: 0, expected: false)
        try await save(age: 200, key: "B")
        await checkWeeklyGate(db, login: "B", lookups: 1, expected: true)

        // A newer 5h reading with an expired window ends free polling.
        let end = now.addingTimeInterval(-30)
        var session = makeSnapshot(capturedAt: now.addingTimeInterval(-100), windowEndsAt: end)
        session.accountKey = "B"
        session.rawJSON = #"{"rate_limits":{"five_hour":{"used_percentage":10,"resets_at":\#(Int(end.timeIntervalSince1970))}}}"#
        try await repo.create(session)
        await checkWeeklyGate(db, login: "B", lookups: 0, expected: false)
    }

    @Test("Trusted weekly-only Claude with idle checking off checks until its weekly reset")
    func claudeWeeklyOnlyIdleOffFollowsWeeklyWindow() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: false)
        let snapshotRepo = GRDBUsageSnapshotRepository(database: db)
        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: GRDBActualWindow5hRepository(database: db),
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: snapshotRepo,
            currentAccountKey: { _ in "A" },
            localActivityDetector: Self.emptyDetector()
        )

        // A week in use: checks continue until its reset.
        let reset = now.addingTimeInterval(600)
        try await snapshotRepo.create(makeClaudeWeeklyOnlySnapshot(
            capturedAt: now.addingTimeInterval(-300),
            weeklyUsed: 12,
            weeklyResetsAt: reset
        ))
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
        // Once that reading's week has reset, checks stop: the reading is
        // still inside the lookback, but its window is over and nothing has
        // read the new week yet.
        #expect(await gate.shouldCheck(providerID: .claude, now: reset.addingTimeInterval(60)) == false)

        // A week nobody has used yet counts as closed.
        try await snapshotRepo.create(makeClaudeWeeklyOnlySnapshot(
            capturedAt: now.addingTimeInterval(-60),
            weeklyUsed: 0,
            weeklyResetsAt: reset
        ))
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
    }

    @Test("Weekly-only Claude with idle checking on polls without local activity")
    func claudeWeeklyOnlyIdleOnPolls() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: true)
        let snapshotRepo = GRDBUsageSnapshotRepository(database: db)
        let plannedRepo = GRDBPlannedWindowRepository(database: db)
        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: GRDBActualWindow5hRepository(database: db),
            plannedWindowRepository: plannedRepo,
            usageSnapshotRepository: snapshotRepo,
            currentAccountKey: { _ in "A" },
            localActivityDetector: Self.emptyDetector()
        )

        // Unused week, no transcripts, and a planned window coming up: a 5h
        // plan would stay silent, but there is no 5h window to protect.
        try await snapshotRepo.create(makeClaudeWeeklyOnlySnapshot(
            capturedAt: now.addingTimeInterval(-300),
            weeklyUsed: 0,
            weeklyResetsAt: now.addingTimeInterval(3 * 24 * 3600)
        ))
        try await plannedRepo.create(PlannedWindow(
            providerID: .claude,
            startAt: now.addingTimeInterval(3600),
            status: .scheduled
        ))
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("A weekly normalized window is never read as an open 5h window")
    func weeklyNormalizedWindowIsNoFiveHourBoundary() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let settings = GRDBAppSettingsRepository(database: db)
        try await settings.set(AppSettingsKeys.checkUsageWhenIdle(for: .claude), value: false)
        let snapshotRepo = GRDBUsageSnapshotRepository(database: db)
        let gate = UsageCheckGate.make(
            appSettings: settings,
            actual5hRepository: GRDBActualWindow5hRepository(database: db),
            plannedWindowRepository: GRDBPlannedWindowRepository(database: db),
            usageSnapshotRepository: snapshotRepo,
            currentAccountKey: Self.unexpectedLookup,
            localActivityDetector: Self.emptyDetector()
        )

        // An older 5h boundary, then a newer reading whose raw payload does not
        // parse but whose normalized window is a week long: the plan has no 5h
        // window now, so neither boundary keeps the gate open.
        try await snapshotRepo.create(makeSnapshot(
            capturedAt: now.addingTimeInterval(-600),
            windowEndsAt: now.addingTimeInterval(3600)
        ))
        let weeklyEnd = now.addingTimeInterval(3 * 24 * 3600)
        try await snapshotRepo.create(UsageSnapshot(
            providerID: .claude,
            capturedAt: now.addingTimeInterval(-60),
            rawJSON: "{}",
            normalizedJSON: UsageNormalizer.encode(NormalizedUsage(
                providerID: .claude,
                capturedAt: now.addingTimeInterval(-60),
                windowStartedAt: weeklyEnd.addingTimeInterval(-7 * 24 * 3600),
                windowEndsAt: weeklyEnd,
                usedPercentage: 12
            ))
        ))
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
    }

    /// A weekly-only Claude reading (no `five_hour`), normalized the way the
    /// collector stores it: to the weekly window.
    private func makeClaudeWeeklyOnlySnapshot(
        capturedAt: Date,
        weeklyUsed: Int,
        weeklyResetsAt: Date,
        accountKey: String? = "A",
        screen: Bool = false
    ) -> UsageSnapshot {
        let source = screen ? #""c5h_rate_limits_source":"usage_screen","# : ""
        let rawJSON = #"{\#(source)"rate_limits":{"seven_day":{"used_percentage":\#(weeklyUsed),"resets_at":\#(Int(weeklyResetsAt.timeIntervalSince1970))}}}"#
        return UsageSnapshot(
            providerID: .claude,
            capturedAt: capturedAt,
            rawJSON: rawJSON,
            normalizedJSON: UsageNormalizer.encode(
                UsageNormalizer.normalize(rawJSON: rawJSON, providerID: .claude, capturedAt: capturedAt)
            ),
            accountKey: accountKey
        )
    }

    /// A weekly-only Codex reading: the weekly limit in the primary slot.
    private func makeCodexSnapshot(
        capturedAt: Date,
        weeklyUsed: Int,
        weeklyResetsAt: Date
    ) -> UsageSnapshot {
        let rawJSON = #"{"rateLimits":{"primary":{"usedPercent":\#(weeklyUsed),"windowDurationMins":10080,"resetsAt":\#(Int(weeklyResetsAt.timeIntervalSince1970))},"secondary":null}}"#
        let status = try? CodexUsageStatus.parseAny(rawJSON, capturedAt: capturedAt)
        return UsageSnapshot(
            providerID: .codex,
            capturedAt: capturedAt,
            rawJSON: rawJSON,
            normalizedJSON: status.map {
                UsageNormalizer.encode($0.normalizedUsage(providerID: .codex, capturedAt: capturedAt))
            } ?? "{}"
        )
    }

    private static func unexpectedLookup(_ providerID: ProviderID) async -> String? {
        Issue.record("Unexpected account lookup for \(providerID)")
        return nil
    }

    private static func emptyDetector() -> ClaudeLocalActivityDetector {
        ClaudeLocalActivityDetector(
            projectsDirectory: FileManager.default.temporaryDirectory
                .appendingPathComponent("c5h-tests-missing-\(UUID().uuidString)", isDirectory: true),
            excludedProjectPaths: []
        )
    }

    private func makeSnapshot(capturedAt: Date, windowEndsAt: Date) -> UsageSnapshot {
        let normalized = NormalizedUsage(
            providerID: .claude,
            capturedAt: capturedAt,
            windowStartedAt: windowEndsAt.addingTimeInterval(-5 * 3600),
            windowEndsAt: windowEndsAt,
            usedPercentage: 0
        )
        return UsageSnapshot(
            providerID: .claude,
            capturedAt: capturedAt,
            rawJSON: "{}",
            normalizedJSON: UsageNormalizer.encode(normalized)
        )
    }

    private func makeProjectsDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("c5h-tests-projects-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeTranscript(
        in projects: URL,
        project: String,
        name: String,
        modifiedAt: Date
    ) throws {
        let directory = projects.appendingPathComponent(project, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(name)
        try Data("{}\n".utf8).write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: modifiedAt],
            ofItemAtPath: file.path
        )
    }

    private func removeDirectory(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}

private struct StaticAppSettingsRepository: AppSettingsRepository {
    var idleCheckEnabled: Bool

    func get<T: Decodable & Sendable>(_ key: String, as type: T.Type) async throws -> T? {
        if type == Bool.self {
            return idleCheckEnabled as? T
        }
        return nil
    }

    func set<T: Encodable & Sendable>(_ key: String, value: T) async throws {}

    func remove(_ key: String) async throws {}
}

private struct EmptyActualWindow5hRepository: ActualWindow5hRepository {
    func fetchAll() async throws -> [ActualWindow5h] { [] }

    func fetchWindows(for interval: DateInterval) async throws -> [ActualWindow5h] { [] }

    func create(_ window: ActualWindow5h) async throws {}

    func update(_ window: ActualWindow5h) async throws {}

    func upsertByEndAt(_ window: ActualWindow5h, tolerance: TimeInterval) async throws {}
}

private struct ThrowingActualWindow5hRepository: ActualWindow5hRepository {
    private struct ReadFailure: Error {}

    func fetchAll() async throws -> [ActualWindow5h] { throw ReadFailure() }

    func fetchWindows(for interval: DateInterval) async throws -> [ActualWindow5h] {
        throw ReadFailure()
    }

    func create(_ window: ActualWindow5h) async throws {}

    func update(_ window: ActualWindow5h) async throws {}

    func upsertByEndAt(_ window: ActualWindow5h, tolerance: TimeInterval) async throws {}
}

private struct EmptyUsageSnapshotRepository: UsageSnapshotRepository {
    func create(_ snapshot: UsageSnapshot) async throws {}

    func fetchLatest(providerID: ProviderID) async throws -> UsageSnapshot? { nil }

    func fetchInRange(providerID: ProviderID, interval: DateInterval) async throws -> [UsageSnapshot] { [] }
}

private struct ThrowingUsageSnapshotRepository: UsageSnapshotRepository {
    private struct ReadFailure: Error {}

    func create(_ snapshot: UsageSnapshot) async throws {}

    func fetchLatest(providerID: ProviderID) async throws -> UsageSnapshot? {
        throw ReadFailure()
    }

    func fetchInRange(providerID: ProviderID, interval: DateInterval) async throws -> [UsageSnapshot] {
        throw ReadFailure()
    }
}

private actor RecordingPlannedWindowRepository: PlannedWindowRepository {
    private let windows: [PlannedWindow]
    private var fetchAllCount = 0
    private var intervals: [DateInterval] = []

    init(windows: [PlannedWindow]) {
        self.windows = windows
    }

    func fetchAll() async throws -> [PlannedWindow] {
        fetchAllCount += 1
        return windows
    }

    func fetchWindows(for interval: DateInterval) async throws -> [PlannedWindow] {
        intervals.append(interval)
        return windows
    }

    func fetch(id: UUID) async throws -> PlannedWindow? {
        windows.first { $0.id == id }
    }

    func create(_ window: PlannedWindow) async throws {}

    func update(_ window: PlannedWindow) async throws {}

    func delete(id: UUID) async throws {}

    func deleteWithPendingPromptCleanup(id: UUID) async throws {}

    func fetchAllCallCount() -> Int {
        fetchAllCount
    }

    func fetchWindowIntervals() -> [DateInterval] {
        intervals
    }
}
