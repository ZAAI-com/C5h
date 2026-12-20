import Foundation
import Testing
@testable import C5hCore
@testable import C5hStore

@Suite("UsageSnapshotRepository weekly-only detection")
struct IsWeeklyOnlyTests {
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

    private static let claudeWeeklyOnly = """
        {"rate_limits":{"seven_day":{"used_percentage":69,"resets_at":1780500000}}}
        """
    private static let claudeFiveHourAndWeekly = """
        {"rate_limits":{"five_hour":{"used_percentage":12,"resets_at":1780003600},"seven_day":{"used_percentage":73,"resets_at":1780500000}}}
        """

    private func snapshot(_ providerID: ProviderID, rawJSON: String, offset: TimeInterval = 0) -> UsageSnapshot {
        UsageSnapshot(
            providerID: providerID,
            capturedAt: Date(timeIntervalSince1970: 1_780_000_000 + offset),
            rawJSON: rawJSON,
            normalizedJSON: "{}"
        )
    }
}
