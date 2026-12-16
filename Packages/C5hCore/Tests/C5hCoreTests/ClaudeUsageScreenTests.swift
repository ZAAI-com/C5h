import Foundation
import Testing
@testable import C5hCore

@Suite("ClaudeUsageScreen")
struct ClaudeUsageScreenTests {
    private static let esc = "\u{1B}"
    /// 2026-12-07 01:00 UTC (02:00 in Berlin).
    private static let capturedAt = Date(timeIntervalSince1970: 1_796_605_200)
    /// 2026-12-07 18:00 UTC, 7pm in Berlin: the weekly reset statusLine reports.
    private static let weeklyReset: TimeInterval = 1_796_666_400

    private static func column(_ n: Int) -> String { "\(esc)[\(n)G" }

    /// First frame of the `/usage` dialog as Claude 2.1.337 draws it: words
    /// placed with absolute columns, values from its cache, and a pending
    /// refresh. Rows 0 to 16; the cursor ends on row 17.
    private static var cachedFrame: String {
        let bar70 = String(repeating: "█", count: 35)
        let bar100 = String(repeating: "█", count: 50)
        return [
            "\(column(3))Current\(column(11))week\(column(16))(all\(column(21))models)",
            "",
            "\(column(3))\(bar70)\(column(54))70%\(column(58))used",
            "",
            "\(column(3))Resets\(column(10))Dec\(column(14))7\(column(16))at\(column(19))6:59pm\(column(26))(Europe/Berlin)",
            "",
            "",
            "\(column(3))Current\(column(11))week\(column(16))(Fable)",
            "",
            "\(column(3))\(bar100)\(column(54))100%\(column(59))used",
            "",
            "\(column(3))Resets\(column(10))Dec\(column(14))7\(column(16))at\(column(19))6:59pm\(column(26))(Europe/Berlin)",
            "",
            "",
            "\(column(3))Refreshing\(column(14))usage…",
            "",
            "\(column(3))←/→\(column(7))to\(column(10))switch",
            "",
        ].joined(separator: "\r\n")
    }

    /// The refresh, patched in by diff exactly as observed: only changed
    /// cells are written, so "7pm (Europe/Berlin)" never appears in the
    /// stream in one piece.
    private static var refreshPatch: String {
        [
            // Row 4: 6:59pm -> 7pm. Column 31's "e" is unchanged and skipped.
            "\(esc)[13A\(esc)[18C7pm (Europe/B\(column(33))rlin)\(esc)[K\r\n",
            // Row 11, the Fable reset.
            "\(esc)[6B\(esc)[18C7pm (Europe/B\(column(33))rlin)\(esc)[K",
            // Row 2: 70% -> 71%, a single cell.
            "\(esc)[9A\(column(55))1",
            // Row 14: the footer moves up over "Refreshing usage…".
            "\(esc)[12B\r\(esc)[2C←/→ to switch\(esc)[K\r\n",
            "\(esc)[1B\(esc)[2C\(esc)[K",
        ].joined()
    }

    /// Esc closes the dialog: the renderer clears every row from the top.
    private static var dismissal: String {
        "\(esc)[H" + String(repeating: "\(esc)[2K\(esc)[1B", count: 39)
    }

    private func reading(of screen: ClaudeUsageScreen?, scope: String) -> ClaudeUsageScreenSection? {
        screen?.sections.first { $0.period == .week && $0.scope == scope }
    }

    @Test("Reads both weekly sections from the cached first frame")
    func readsCachedFrame() throws {
        var reader = ClaudeUsageScreenReader(rows: 40, columns: 1200)
        reader.feed(Self.cachedFrame, capturedAt: Self.capturedAt)

        let allModels = try #require(reading(of: reader.screen, scope: "all models"))
        #expect(allModels.usedPercentage == 70)
        #expect(allModels.resetsAt.timeIntervalSince1970 == Self.weeklyReset - 60)
        #expect(allModels.resetsText == "Dec 7 at 6:59pm (Europe/Berlin)")
        let fable = try #require(reading(of: reader.screen, scope: "Fable"))
        #expect(fable.usedPercentage == 100)
        // Refresh pending: not settled yet.
        #expect(!reader.isSettled)
    }

    @Test("A frame received only down to its first section is not settled")
    func partialFrameNotSettled() throws {
        let rows = Self.cachedFrame.components(separatedBy: "\r\n")
        var reader = ClaudeUsageScreenReader(rows: 40, columns: 1200)
        reader.feed(rows.prefix(5).joined(separator: "\r\n"), capturedAt: Self.capturedAt)

        // The Fable section and the refresh indicator below it are still on
        // their way, so closing the dialog now would lose them.
        _ = try #require(reading(of: reader.screen, scope: "all models"))
        #expect(reading(of: reader.screen, scope: "Fable") == nil)
        #expect(!reader.isSettled)
    }

    @Test("The refreshed values win even though the stream only carries the changed cells")
    func refreshedValuesWin() throws {
        let stream = Self.cachedFrame + Self.refreshPatch
        #expect(!stream.contains("7pm (Europe/Berlin)"))

        var reader = ClaudeUsageScreenReader(rows: 40, columns: 1200)
        reader.feed(Self.cachedFrame, capturedAt: Self.capturedAt)
        reader.feed(Self.refreshPatch, capturedAt: Self.capturedAt)

        let allModels = try #require(reading(of: reader.screen, scope: "all models"))
        #expect(allModels.usedPercentage == 71)
        #expect(allModels.resetsAt.timeIntervalSince1970 == Self.weeklyReset)
        #expect(allModels.resetsText == "Dec 7 at 7pm (Europe/Berlin)")
        let fable = try #require(reading(of: reader.screen, scope: "Fable"))
        #expect(fable.usedPercentage == 100)
        #expect(fable.resetsAt.timeIntervalSince1970 == Self.weeklyReset)
        #expect(reader.isSettled)
        #expect(reader.screen?.weeklyModelLimits(asOf: Self.capturedAt).keys.sorted() == ["Fable"])
    }

    @Test("Readings survive the dialog closing")
    func survivesDismissal() throws {
        var reader = ClaudeUsageScreenReader(rows: 40, columns: 1200)
        reader.feed(Self.cachedFrame + Self.refreshPatch, capturedAt: Self.capturedAt)
        reader.feed(Self.dismissal, capturedAt: Self.capturedAt)

        #expect(reading(of: reader.screen, scope: "all models")?.usedPercentage == 71)
        #expect(reading(of: reader.screen, scope: "Fable")?.usedPercentage == 100)
        #expect(!reader.isSettled)
    }

    @Test("Byte-sized reads, with sequences and glyphs split, give the same final reading")
    func tinyChunks() throws {
        var reader = ClaudeUsageScreenReader(rows: 40, columns: 1200)
        let scalars = Array((Self.cachedFrame + Self.refreshPatch + Self.dismissal).unicodeScalars)
        var index = 0
        while index < scalars.count {
            let end = min(index + 3, scalars.count)
            var chunk = String.UnicodeScalarView()
            chunk.append(contentsOf: scalars[index..<end])
            reader.feed(String(chunk), capturedAt: Self.capturedAt)
            index = end
        }

        let allModels = try #require(reading(of: reader.screen, scope: "all models"))
        #expect(allModels.usedPercentage == 71)
        #expect(allModels.resetsAt.timeIntervalSince1970 == Self.weeklyReset)
        #expect(reading(of: reader.screen, scope: "Fable")?.resetsAt.timeIntervalSince1970 == Self.weeklyReset)
        #expect(reader.screen?.sections.count == 2)
    }

    @Test("Whole-transcript parsing sees frames a later redraw removed")
    func parsesTranscript() throws {
        let transcript = Self.cachedFrame + Self.refreshPatch + Self.dismissal
        let screen = try #require(ClaudeUsageScreen.parse(transcript: transcript, capturedAt: Self.capturedAt))
        #expect(screen.weeklyModelLimits(asOf: Self.capturedAt)["Fable"]?.usedPercentage == 100)
        #expect(reading(of: screen, scope: "all models")?.usedPercentage == 71)
    }

    @Test("A transcript without the dialog has no reading")
    func noDialog() {
        #expect(ClaudeUsageScreen.parse(transcript: "fake claude banner\r\n❯ ", capturedAt: Self.capturedAt) == nil)
    }

    @Test("The input prompt counts once drawn, even after a redraw clears it")
    func promptShown() {
        var reader = ClaudeUsageScreenReader(rows: 40, columns: 1200)
        reader.feed("\(Self.column(2))Claude\(Self.column(9))Code\r\n", capturedAt: Self.capturedAt)
        #expect(!reader.hasShownPrompt)
        reader.feed("\r\n❯\u{00A0}Try something\r\n", capturedAt: Self.capturedAt)
        #expect(reader.hasShownPrompt)
        reader.feed(Self.dismissal, capturedAt: Self.capturedAt)
        #expect(reader.hasShownPrompt)
    }

    // MARK: - Reset formats

    private func section(_ text: String, capturedAt: Date = capturedAt) -> ClaudeUsageScreenSection? {
        ClaudeUsageScreen.sections(inScreenText: text, capturedAt: capturedAt).first
    }

    @Test("A session reset without a date is the next occurrence of that time")
    func datelessReset() throws {
        let text = "Current session\n▌▌ 12% used\nResets 7am (Europe/Berlin)"
        // 02:00 in Berlin: 7am is later today (06:00 UTC).
        let morning = try #require(section(text))
        #expect(morning.period == .session)
        #expect(morning.scope == nil)
        #expect(morning.usedPercentage == 12)
        #expect(morning.resetsAt.timeIntervalSince1970 == 1_796_623_200)
        // 11:00 in Berlin: 7am already passed, so it is tomorrow's.
        let later = try #require(section(text, capturedAt: Self.capturedAt.addingTimeInterval(9 * 3600)))
        #expect(later.resetsAt.timeIntervalSince1970 == 1_796_623_200 + 86_400)
    }

    @Test("A dated reset across New Year lands in the next year")
    func newYearReset() throws {
        let december30 = Self.capturedAt.addingTimeInterval(23 * 86_400)
        let reset = try #require(section(
            "Current week (all models) 5% used Resets Jan 2 at 7pm (Europe/Berlin)",
            capturedAt: december30
        ))
        // 2027-01-02 18:00 UTC.
        #expect(reset.resetsAt.timeIntervalSince1970 == Self.weeklyReset + 26 * 86_400)
    }

    @Test("A dated reset from a frame more than a day stale is dropped, not moved to next year")
    func staleDatedResetIsDropped() {
        #expect(section("Current week (Fable) 100% used Resets Dec 5 at 7pm (Europe/Berlin)") == nil)
    }

    @Test("Garbled diff frames are rejected", arguments: [
        "Current week (Fable) 100% used Resets Dec 7 at 7pm (Europ /Berlin)",
        "Current week (Fable) 100% used Resets Dec 7 at 7pm (Europe/Be/Berlin)",
        "Current week (Fable) 1 0% used Resets Dec 7 at 7pm (Europe/Berlin)",
        "Current week (Fable) 100% used Resets in 3 hr (Europe/Berlin)",
        "Current week (Fable) 100% used Resets Dec 7 at 13pm (Europe/Berlin)",
    ])
    func rejectsGarbled(text: String) {
        #expect(section(text) == nil)
    }

    // MARK: - Payload merge

    @Test("Merging keeps the statusLine limits and adds the screen block")
    func mergeIntoPayload() throws {
        let payload = #"{"rate_limits":{"seven_day":{"used_percentage":69,"resets_at":1796666400}}}"#
        var reader = ClaudeUsageScreenReader(rows: 40, columns: 1200)
        reader.feed(Self.cachedFrame + Self.refreshPatch, capturedAt: Self.capturedAt)
        let screen = try #require(reader.screen)

        let merged = try #require(ClaudeUsageScreen.merge(screen, intoPayload: payload))
        #expect(merged.contains(#""c5h_usage_screen""#))
        #expect(merged.contains(#""scope":"Fable""#))
        #expect(merged.contains(#""resets_text":"Dec 7 at 7pm (Europe/Berlin)""#))

        let status = try ClaudeUsageStatus.parsePayload(merged)
        #expect(status.sevenDay?.usedPercentage == 69)
        #expect(status.sevenDay?.resetsAt.timeIntervalSince1970 == Self.weeklyReset)
        #expect(status.usageScreen == screen)
    }

    // MARK: - Screen fallback

    @Test("The settled reading is kept from the first settled frame only")
    func settledScreen() throws {
        var reader = ClaudeUsageScreenReader(rows: 40, columns: 1200)
        reader.feed(Self.cachedFrame, capturedAt: Self.capturedAt)
        #expect(reader.settledScreen == nil)
        reader.feed(Self.refreshPatch, capturedAt: Self.capturedAt)
        let settled = try #require(reader.settledScreen)
        #expect(reading(of: settled, scope: "all models")?.usedPercentage == 71)
        // A later frame that is also settled, with a changed reading (row 2:
        // 71% -> 72%), must not replace the first one.
        reader.feed("\(Self.esc)[3;55H2", capturedAt: Self.capturedAt)
        #expect(reading(of: reader.screen, scope: "all models")?.usedPercentage == 72)
        #expect(reader.settledScreen == settled)
        reader.feed(Self.dismissal, capturedAt: Self.capturedAt)
        #expect(reader.settledScreen == settled)
    }

    @Test("A statusLine-shaped payload is built from the account-wide sections")
    func rateLimitsPayload() throws {
        let sections = ClaudeUsageScreen.sections(
            inScreenText: "Current session 12% used Resets 7am (Europe/Berlin) "
                + "Current week (all models) 71% used Resets Dec 7 at 7pm (Europe/Berlin) "
                + "Current week (Fable) 100% used Resets Dec 7 at 7pm (Europe/Berlin)",
            capturedAt: Self.capturedAt
        )
        let payload = try #require(ClaudeUsageScreen(sections: sections).rateLimitsPayload)
        #expect(payload.contains(#""c5h_rate_limits_source":"usage_screen""#))

        let status = try ClaudeUsageStatus.parsePayload(payload)
        #expect(status.sevenDay?.usedPercentage == 71)
        #expect(status.sevenDay?.resetsAt.timeIntervalSince1970 == Self.weeklyReset)
        #expect(status.fiveHour?.usedPercentage == 12)
        #expect(status.fiveHour?.resetsAt.timeIntervalSince1970 == 1_796_623_200)
    }

    @Test("A screen with only model-scoped limits gives no payload")
    func rateLimitsPayloadNeedsAccountWide() throws {
        let sections = ClaudeUsageScreen.sections(
            inScreenText: "Current week (Fable) 100% used Resets Dec 7 at 7pm (Europe/Berlin)",
            capturedAt: Self.capturedAt
        )
        #expect(sections.count == 1)
        #expect(ClaudeUsageScreen(sections: sections).rateLimitsPayload == nil)
    }

    @Test("Weekly model limits are read back from a stored raw payload")
    func weeklyModelLimitsFromRawJSON() throws {
        var reader = ClaudeUsageScreenReader(rows: 40, columns: 1200)
        reader.feed(Self.cachedFrame + Self.refreshPatch, capturedAt: Self.capturedAt)
        let payload = #"{"rate_limits":{"seven_day":{"used_percentage":71,"resets_at":1796666400}}}"#
        let screen = try #require(reader.screen)
        let merged = try #require(ClaudeUsageScreen.merge(screen, intoPayload: payload))

        let limits = ClaudeUsageScreen.weeklyModelLimits(fromRawJSON: merged, asOf: Self.capturedAt)
        #expect(limits.keys.sorted() == ["Fable"])
        #expect(limits["Fable"]?.usedPercentage == 100)
        #expect(ClaudeUsageScreen.weeklyModelLimits(fromRawJSON: payload, asOf: Self.capturedAt).isEmpty)
        #expect(ClaudeUsageScreen.weeklyModelLimits(fromRawJSON: "not json", asOf: Self.capturedAt).isEmpty)
    }

    @Test("A model limit that has reset is not returned")
    func expiredModelLimitIsDropped() throws {
        var reader = ClaudeUsageScreenReader(rows: 40, columns: 1200)
        reader.feed(Self.cachedFrame + Self.refreshPatch, capturedAt: Self.capturedAt)
        let screen = try #require(reader.screen)
        let reset = Date(timeIntervalSince1970: Self.weeklyReset)

        #expect(screen.weeklyModelLimits(asOf: reset.addingTimeInterval(-1)).keys.sorted() == ["Fable"])
        // At or after the reset it is last week's reading (a cached frame
        // shown just after the reset carries it).
        #expect(screen.weeklyModelLimits(asOf: reset).isEmpty)
        #expect(screen.weeklyModelLimits(asOf: reset.addingTimeInterval(3_600)).isEmpty)

        let payload = #"{"rate_limits":{"seven_day":{"used_percentage":71,"resets_at":1796666400}}}"#
        let merged = try #require(ClaudeUsageScreen.merge(screen, intoPayload: payload))
        #expect(ClaudeUsageScreen.weeklyModelLimits(fromRawJSON: merged, asOf: reset).isEmpty)
    }

    @Test("Merging into a non-object payload fails instead of corrupting it")
    func mergeRejectsNonObject() {
        let screen = ClaudeUsageScreen(sections: [])
        #expect(ClaudeUsageScreen.merge(screen, intoPayload: "[1,2]") == nil)
        #expect(ClaudeUsageScreen.merge(screen, intoPayload: "not json") == nil)
    }

    // MARK: - Reconciling screen-only readings

    /// A screen-only snapshot reading `weekly`% (and `session`% when given)
    /// with the given weekly reset.
    private static func screenSnapshot(
        weekly: Int,
        session: Int? = nil,
        resetsAt: TimeInterval = weeklyReset
    ) throws -> UsageSnapshot {
        let resetText = resetsAt == weeklyReset ? "7pm" : "6:59pm"
        var text = ""
        if let session {
            text += "Current session \(session)% used Resets 7am (Europe/Berlin) "
        }
        text += "Current week (all models) \(weekly)% used Resets Dec 7 at \(resetText) (Europe/Berlin) "
            + "Current week (Fable) 40% used Resets Dec 7 at 7pm (Europe/Berlin)"
        let screen = ClaudeUsageScreen(sections: ClaudeUsageScreen.sections(inScreenText: text, capturedAt: capturedAt))
        let payload = try #require(screen.rateLimitsPayload)
        let rawJSON = try #require(ClaudeUsageScreen.merge(screen, intoPayload: payload))
        return UsageSnapshot(
            providerID: .claude,
            capturedAt: capturedAt,
            rawJSON: rawJSON,
            normalizedJSON: "{}",
            accountKey: "account-a"
        )
    }

    /// A statusLine snapshot (Claude's own payload) reading `weekly`%.
    private static func payloadSnapshot(
        weekly: Int,
        session: Int? = nil,
        resetsAt: TimeInterval = weeklyReset
    ) -> UsageSnapshot {
        let sessionPart = session.map { #""five_hour":{"used_percentage":\#($0),"resets_at":1796623200},"# } ?? ""
        return UsageSnapshot(
            providerID: .claude,
            capturedAt: capturedAt.addingTimeInterval(-300),
            rawJSON: #"{"rate_limits":{\#(sessionPart)"seven_day":{"used_percentage":\#(weekly),"resets_at":\#(Int(resetsAt))}}}"#,
            normalizedJSON: "{}"
        )
    }

    private static func weekly(_ snapshot: UsageSnapshot) throws -> RateLimitWindow {
        try #require(try ClaudeUsageStatus.parsePayload(snapshot.rawJSON).sevenDay)
    }

    @Test("A screen-only reading never rises above or dips below the payload scale", arguments: [
        // (screen, previous payload, expected)
        (72, 71, 71.0),   // screen rounds up: stays at the previous reading
        (71, 71, 71.0),   // equal: no dip below the previous reading
        (74, 71, 73.0),   // real rise: 1 below the screen
        (3, 100, 2.0),    // below the previous: the window was re-baselined
        (0, 0, 0.0),
    ])
    func reconcileAgainstPrevious(screen: Int, previous: Int, expected: Double) throws {
        let snapshot = try Self.screenSnapshot(weekly: screen)
        let reconciled = ClaudeUsageScreen.reconcile(snapshot, previous: Self.payloadSnapshot(weekly: previous))
        #expect(try Self.weekly(reconciled).usedPercentage == expected)
        #expect(reconciled.id == snapshot.id)
        #expect(reconciled.capturedAt == snapshot.capturedAt)
        #expect(reconciled.accountKey == "account-a")
        #expect(UsageNormalizer.decode(reconciled.normalizedJSON)?.usedPercentage == expected)
    }

    @Test("Without a previous reading of the same window, the screen counts 1 lower")
    func reconcileWithoutSameWindowPrevious() throws {
        let snapshot = try Self.screenSnapshot(weekly: 72)
        #expect(try Self.weekly(ClaudeUsageScreen.reconcile(snapshot, previous: nil)).usedPercentage == 71)
        let lastWeek = Self.payloadSnapshot(weekly: 90, resetsAt: Self.weeklyReset - 7 * 24 * 3600)
        #expect(try Self.weekly(ClaudeUsageScreen.reconcile(snapshot, previous: lastWeek)).usedPercentage == 71)
        let zero = try Self.screenSnapshot(weekly: 0)
        #expect(try Self.weekly(ClaudeUsageScreen.reconcile(zero, previous: nil)).usedPercentage == 0)
    }

    @Test("A minute-early screen reset snaps to the previous reading's")
    func reconcileSnapsReset() throws {
        let snapshot = try Self.screenSnapshot(weekly: 72, resetsAt: Self.weeklyReset - 60)
        #expect(try Self.weekly(snapshot).resetsAt.timeIntervalSince1970 == Self.weeklyReset - 60)
        let reconciled = ClaudeUsageScreen.reconcile(snapshot, previous: Self.payloadSnapshot(weekly: 71))
        #expect(try Self.weekly(reconciled).resetsAt.timeIntervalSince1970 == Self.weeklyReset)
    }

    @Test("The session limit follows the same rule")
    func reconcileSession() throws {
        let snapshot = try Self.screenSnapshot(weekly: 72, session: 13)
        let reconciled = ClaudeUsageScreen.reconcile(
            snapshot,
            previous: Self.payloadSnapshot(weekly: 71, session: 12)
        )
        let status = try ClaudeUsageStatus.parsePayload(reconciled.rawJSON)
        #expect(status.fiveHour?.usedPercentage == 12)
        #expect(status.sevenDay?.usedPercentage == 71)
    }

    @Test("The screen's own numbers and the source tag are kept as read")
    func reconcileKeepsScreen() throws {
        let snapshot = try Self.screenSnapshot(weekly: 72)
        let reconciled = ClaudeUsageScreen.reconcile(snapshot, previous: Self.payloadSnapshot(weekly: 71))
        #expect(ClaudeUsageScreen.isScreenSourced(reconciled))
        #expect(reconciled.rawJSON.contains(#""c5h_rate_limits_reconciled":true"#))
        let screen = try #require(try ClaudeUsageStatus.parsePayload(reconciled.rawJSON).usageScreen)
        #expect(screen.sections.first { $0.scope == ClaudeUsageScreen.allModelsScope }?.usedPercentage == 72)
        #expect(screen.weeklyModelLimits(asOf: Self.capturedAt)["Fable"]?.usedPercentage == 40)
    }

    @Test("Reconciling twice lowers nothing further")
    func reconcileIsIdempotent() throws {
        let previous = Self.payloadSnapshot(weekly: 71)
        let once = ClaudeUsageScreen.reconcile(try Self.screenSnapshot(weekly: 75), previous: previous)
        #expect(try Self.weekly(once).usedPercentage == 74)
        #expect(ClaudeUsageScreen.reconcile(once, previous: previous) == once)
        #expect(ClaudeUsageScreen.reconcile(once, previous: once) == once)
    }

    @Test("Claude's own payload is never touched")
    func reconcileLeavesPayloadAlone() throws {
        let snapshot = Self.payloadSnapshot(weekly: 72)
        #expect(!ClaudeUsageScreen.isScreenSourced(snapshot))
        #expect(ClaudeUsageScreen.reconcile(snapshot, previous: Self.payloadSnapshot(weekly: 71)) == snapshot)
    }
}
