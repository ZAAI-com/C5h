import Foundation
import Testing
@testable import C5hCore
@testable import C5hStore

@Suite("UsageSnapshotRepository weekly-only detection")
struct IsWeeklyOnlyTests {
    private let base = Date(timeIntervalSince1970: Date.now.timeIntervalSince1970.rounded(.down) - 180)

    private static let codexFiveHourAndWeekly = """
        {"rateLimits":{"primary":{"usedPercent":12,"windowDurationMins":300,"resetsAt":1780003600},"secondary":{"usedPercent":73,"windowDurationMins":10080,"resetsAt":1780500000}}}
        """
    private static let codexWeeklyOnly = """
        {"rateLimits":{"primary":{"usedPercent":73,"windowDurationMins":10080,"resetsAt":1780500000}}}
        """

    @Test("Weekly-only status follows the latest snapshot", arguments: [ProviderID.claude, .codex])
    func followsLatestSnapshot(_ provider: ProviderID) async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let repo = GRDBUsageSnapshotRepository(database: db)
        let combined = provider == .claude ? Self.claudeFiveHourAndWeekly : Self.codexFiveHourAndWeekly
        let weekly = provider == .claude ? Self.claudeWeeklyOnly : Self.codexWeeklyOnly

        #expect(await repo.isWeeklyOnly(providerID: provider) == false)

        try await repo.create(snapshot(provider, rawJSON: combined))
        #expect(await repo.isWeeklyOnly(providerID: provider) == false)

        try await repo.create(snapshot(provider, rawJSON: weekly, offset: 60))
        #expect(await repo.isWeeklyOnly(providerID: provider))

        try await repo.create(snapshot(provider, rawJSON: combined, offset: 120))
        #expect(await repo.isWeeklyOnly(providerID: provider) == false)
    }

    @Test("An incomplete Claude screen leaves the last decisive limits in place")
    func skipsIncompleteScreen() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let repo = GRDBUsageSnapshotRepository(database: db)
        let screen = #"{"c5h_rate_limits_source":"usage_screen","rate_limits":{"seven_day":{"used_percentage":69,"resets_at":1780500000}}}"#
        try await repo.create(snapshot(.claude, rawJSON: screen))
        #expect(await repo.latestUsageLimits(providerID: .claude) == nil)
        #expect(await repo.isWeeklyOnly(providerID: .claude) == false)

        try await repo.create(snapshot(.claude, rawJSON: Self.claudeFiveHourAndWeekly, offset: 10))
        try await repo.create(snapshot(.claude, rawJSON: screen, offset: 20))
        #expect(await repo.latestUsageLimits(providerID: .claude)?.hasFiveHourLimit == true)

        try await repo.create(snapshot(.claude, rawJSON: Self.claudeWeeklyOnly, offset: 30))
        try await repo.create(snapshot(.claude, rawJSON: screen, offset: 40))
        #expect(await repo.isWeeklyOnly(providerID: .claude))
    }

    @Test("Display limits look back at most 24 hours")
    func displayLookback() async throws {
        let db = try Database.inMemory()
        try await Seed.runIfNeeded(database: db)
        let repo = GRDBUsageSnapshotRepository(database: db)
        try await repo.create(snapshot(.claude, rawJSON: Self.claudeWeeklyOnly))
        let end = base.addingTimeInterval(24 * 3600)
        #expect(await repo.latestUsageLimits(providerID: .claude, now: end)?.isWeeklyOnly == true)
        #expect(await repo.latestUsageLimits(providerID: .claude, now: end.addingTimeInterval(1)) == nil)
    }

    private static let claudeWeeklyOnly = """
        {"rate_limits":{"seven_day":{"used_percentage":69,"resets_at":1780500000}}}
        """
    private static let claudeFiveHourAndWeekly = """
        {"rate_limits":{"five_hour":{"used_percentage":12,"resets_at":1780003600},"seven_day":{"used_percentage":73,"resets_at":1780500000}}}
        """

    private func snapshot(_ providerID: ProviderID, rawJSON: String, offset: TimeInterval = 0) -> UsageSnapshot {
        UsageSnapshot(
            providerID: providerID,
            capturedAt: base.addingTimeInterval(offset),
            rawJSON: rawJSON,
            normalizedJSON: "{}"
        )
    }
}
