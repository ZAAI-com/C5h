import Foundation
import Testing
@testable import C5hCore

@Suite("Account tagging")
struct AccountTaggingTests {
    // MARK: Account key

    @Test("Account key is stable, opaque and ignores email case")
    func accountKeyIsStableAndCaseInsensitive() throws {
        let key = try #require(ProviderAccountIdentity.accountKey(
            providerID: .claude,
            authStatusOutput: authStatus(email: "Person@Example.com", orgID: "org-1")
        ))
        let again = ProviderAccountIdentity.accountKey(
            providerID: .claude,
            authStatusOutput: authStatus(email: "person@example.com", orgID: "org-1")
        )
        #expect(key == again)
        #expect(key.count == 16)
        #expect(key.allSatisfy { $0.isHexDigit })
        #expect(!key.contains("example"))
    }

    @Test("Email and organization each distinguish accounts")
    func accountKeyDistinguishesEmailAndOrg() {
        let base = ProviderAccountIdentity.accountKey(email: "a@example.com", orgID: "org-1")
        #expect(base != ProviderAccountIdentity.accountKey(email: "b@example.com", orgID: "org-1"))
        #expect(base != ProviderAccountIdentity.accountKey(email: "a@example.com", orgID: "org-2"))
    }

    @Test("No key without both fields, when logged out, or for Codex")
    func accountKeyRequiresIdentity() {
        #expect(ProviderAccountIdentity.accountKey(
            providerID: .claude,
            authStatusOutput: #"{"loggedIn":true,"orgId":"org-1"}"#
        ) == nil)
        #expect(ProviderAccountIdentity.accountKey(
            providerID: .claude,
            authStatusOutput: #"{"loggedIn":true,"email":"a@example.com","orgId":"  "}"#
        ) == nil)
        #expect(ProviderAccountIdentity.accountKey(
            providerID: .claude,
            authStatusOutput: #"{"loggedIn":false,"email":"a@example.com","orgId":"org-1"}"#
        ) == nil)
        #expect(ProviderAccountIdentity.accountKey(providerID: .claude, authStatusOutput: "not json") == nil)
        #expect(ProviderAccountIdentity.accountKey(
            providerID: .codex,
            authStatusOutput: authStatus(email: "a@example.com", orgID: "org-1")
        ) == nil)
    }

    @Test("Lookup runs auth status and derives the key from its output")
    func lookupRunsAuthStatus() async throws {
        let dir = try TempDirectory.make()
        defer { try? TempDirectory.cleanup(dir) }
        let script = try makeScript(in: dir, name: "claude", body: """
            if [ "$1 $2 $3" = "auth status --json" ]; then
              printf '%s' '\(authStatus(email: "a@example.com", orgID: "org-1"))'
              exit 0
            fi
            exit 2
            """)

        let key = await ProviderAccountIdentity.lookup(providerID: .claude, executableURL: script)()
        #expect(key == ProviderAccountIdentity.accountKey(email: "a@example.com", orgID: "org-1"))
    }

    @Test("Lookup yields nil on a failing or hanging CLI")
    func lookupFailsClosed() async throws {
        let dir = try TempDirectory.make()
        defer { try? TempDirectory.cleanup(dir) }
        let failing = try makeScript(in: dir, name: "failing", body: """
            printf '%s' '\(authStatus(email: "a@example.com", orgID: "org-1"))'
            exit 1
            """)
        let hanging = try makeScript(in: dir, name: "hanging", body: "sleep 30")

        #expect(await ProviderAccountIdentity.lookup(providerID: .claude, executableURL: failing)() == nil)
        let started = Date()
        let hung = await ProviderAccountIdentity.lookup(
            providerID: .claude,
            executableURL: hanging,
            timeoutSeconds: 0.5
        )()
        #expect(hung == nil)
        #expect(Date().timeIntervalSince(started) < 10)
    }

    @Test("Lookup returns at the CLI's exit even when a background child keeps stdout open")
    func lookupIgnoresDescendantHoldingStdout() async throws {
        let dir = try TempDirectory.make()
        defer { try? TempDirectory.cleanup(dir) }
        let script = try makeScript(in: dir, name: "claude", body: """
            printf '%s' '\(authStatus(email: "a@example.com", orgID: "org-1"))'
            sleep 5 &
            exit 0
            """)

        let started = Date()
        let key = await ProviderAccountIdentity.lookup(
            providerID: .claude,
            executableURL: script,
            timeoutSeconds: 1
        )()
        #expect(key == ProviderAccountIdentity.accountKey(email: "a@example.com", orgID: "org-1"))
        #expect(Date().timeIntervalSince(started) < 3)
    }

    @Test("Lookup keeps reading output written in several pieces with gaps")
    func lookupReadsOutputWrittenInPieces() async throws {
        let dir = try TempDirectory.make()
        defer { try? TempDirectory.cleanup(dir) }
        let json = authStatus(email: "a@example.com", orgID: "org-1")
        let split = json.index(json.startIndex, offsetBy: json.count / 2)
        let script = try makeScript(in: dir, name: "claude", body: """
            printf '%s' '\(json[..<split])'
            sleep 0.3
            printf '%s' '\(json[split...])'
            exit 0
            """)

        let key = await ProviderAccountIdentity.lookup(
            providerID: .claude,
            executableURL: script,
            timeoutSeconds: 5
        )()
        #expect(key == ProviderAccountIdentity.accountKey(email: "a@example.com", orgID: "org-1"))
    }

    // MARK: Usage.collect

    @Test("A probe is tagged when the account is the same before and after")
    func collectTagsSnapshotWithStableAccount() async throws {
        let snapshot = try await collect(lookups: ["key-a", "key-a"])
        #expect(snapshot.accountKey == "key-a")
    }

    @Test("A failed account lookup leaves the snapshot untagged")
    func collectLeavesUnknownAccountUntagged() async throws {
        #expect(try await collect(lookups: [nil, nil]).accountKey == nil)
        #expect(try await collect(lookups: ["key-a", nil]).accountKey == nil)
        #expect(try await collect(lookups: [nil, "key-a"]).accountKey == nil)
    }

    @Test("A login switch during the probe skips the reading")
    func collectSkipsSwitchedProbe() async throws {
        await #expect {
            try await collect(lookups: ["key-a", "key-b"])
        } throws: { error in
            guard case .accountChangedDuringUsageCheck(.claude)? = error as? C5hError else { return false }
            return true
        }
    }

    // MARK: Derived windows and scope

    @Test("Derived 5h and 7d windows carry the snapshot's account")
    func derivedWindowsCarryAccountKey() throws {
        let capturedAt = Date(timeIntervalSince1970: 1_778_373_600 - (4 * 3600))
        let snapshot = UsageSnapshot(
            providerID: .claude,
            capturedAt: capturedAt,
            rawJSON: payload(fiveHour: 20, fiveHourResetsAt: 1_778_373_600, sevenDay: 57, sevenDayResetsAt: 1_778_893_200),
            normalizedJSON: "{}",
            accountKey: "key-a"
        )
        let fetcher = UsageFetcher(
            persistSnapshot: { _ in },
            upsertActualWindow5h: { _, _ in },
            upsertActualWindow7d: { _, _ in }
        )

        #expect(try fetcher.derived5h(from: snapshot, now: capturedAt)?.accountKey == "key-a")
        #expect(try fetcher.derived7d(from: snapshot)?.accountKey == "key-a")
    }

    @Test("Scope keeps the current account and untagged rows")
    func scopeIncludesCurrentAndUntagged() {
        let scope = AccountScope(current: "key-a")
        #expect(scope.includes("key-a"))
        #expect(scope.includes(nil))
        #expect(!scope.includes("key-b"))
        #expect(AccountScope.unscoped.includes("key-b"))
        #expect(AccountScope.unscoped.includes(nil))

        let scopes = ProviderAccountScopes([.claude: scope])
        let windows = [
            window(.claude, key: "key-a"),
            window(.claude, key: "key-b"),
            window(.claude, key: nil),
            window(.codex, key: "key-b"),
        ]
        #expect(scopes.filter(windows).map(\.accountKey) == ["key-a", nil, "key-b"])
    }

    @Test("Scoping the 2026-11-04 history removes the false weekly reset")
    func scopedHistoryHasNoCrossAccountWeeklyReset() {
        // Account A at 24% switches to account B (0%) and back. Both report
        // the same weekly reset, so the unscoped series reads A -> B as a
        // sharp same-end recalibration.
        let day = Date(timeIntervalSince1970: 1_793_750_400) // 2026-11-04 00:00 UTC
        let weeklyEnd = 1_794_247_200
        func snapshot(_ hours: Double, _ key: String, fiveHour: Double, fiveEnd: Double, sevenDay: Double) -> UsageSnapshot {
            UsageSnapshot(
                providerID: .claude,
                capturedAt: day.addingTimeInterval(hours * 3600),
                rawJSON: payload(
                    fiveHour: fiveHour,
                    fiveHourResetsAt: Int(day.timeIntervalSince1970 + fiveEnd * 3600),
                    sevenDay: sevenDay,
                    sevenDayResetsAt: weeklyEnd
                ),
                normalizedJSON: "{}",
                accountKey: key
            )
        }
        let snapshots = [
            snapshot(10.5, "A", fiveHour: 56, fiveEnd: 12 + 20.0 / 60, sevenDay: 23),
            snapshot(10.8, "A", fiveHour: 74, fiveEnd: 12 + 20.0 / 60, sevenDay: 24),
            snapshot(11.0, "B", fiveHour: 5, fiveEnd: 15 + 50.0 / 60, sevenDay: 0),
            snapshot(13.9, "B", fiveHour: 93, fiveEnd: 15 + 50.0 / 60, sevenDay: 7),
            snapshot(14.2, "A", fiveHour: 2, fiveEnd: 19, sevenDay: 24),
            snapshot(16.5, "A", fiveHour: 32, fiveEnd: 19, sevenDay: 26),
        ]

        let mixed = UsageHistorySeries(providerID: .claude, snapshots: snapshots)
        #expect(UsageResetDetector.detect(in: mixed).contains { $0.kind == .sevenDay })

        let scoped = UsageHistorySeries(
            providerID: .claude,
            snapshots: AccountScope(current: "A").filter(snapshots)
        )
        #expect(UsageResetDetector.detect(in: scoped).filter { $0.kind == .sevenDay }.isEmpty)
        #expect(scoped.points.compactMap(\.sevenDay) == [23, 24, 24, 26])
    }

    // MARK: Helpers

    private func collect(lookups: [String?]) async throws -> UsageSnapshot {
        let dir = try TempDirectory.make()
        defer { try? TempDirectory.cleanup(dir) }
        let script = try makeScript(in: dir, name: "claude", body: """
            if [ -n "$C5H_USAGE_STATUS_PATH" ]; then
              printf '%s' '\(payload(fiveHour: 42, fiveHourResetsAt: 1_778_373_600, sevenDay: 57, sevenDayResetsAt: 1_778_893_200))' > "$C5H_USAGE_STATUS_PATH"
            fi
            sleep 5
            """)
        let responses = LookupResponses(lookups)
        let usage = Usage(
            providerID: .claude,
            executableURL: script,
            timeoutSeconds: 2,
            lockConfiguration: UsageProbeLockConfiguration(directory: dir.appendingPathComponent("locks")),
            accountKeyLookup: { await responses.next() }
        )
        return try await usage.collect()
    }

    private func makeScript(in dir: URL, name: String, body: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: Data("#!/bin/sh\n\(body)\n".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func authStatus(email: String, orgID: String) -> String {
        #"{"loggedIn":true,"authMethod":"claude.ai","email":"\#(email)","orgId":"\#(orgID)"}"#
    }

    private func payload(fiveHour: Double, fiveHourResetsAt: Int, sevenDay: Double, sevenDayResetsAt: Int) -> String {
        #"{"rate_limits":{"five_hour":{"used_percentage":\#(fiveHour),"resets_at":\#(fiveHourResetsAt)},"seven_day":{"used_percentage":\#(sevenDay),"resets_at":\#(sevenDayResetsAt)}}}"#
    }

    private func window(_ providerID: ProviderID, key: String?) -> ActualWindow5h {
        ActualWindow5h(
            providerID: providerID,
            startAt: Date(timeIntervalSince1970: 1_800_000_000),
            source: .detectedFromUsage,
            confidence: .estimated,
            accountKey: key
        )
    }
}

/// Hands out scripted lookup results in call order.
private actor LookupResponses {
    private var remaining: [String?]

    init(_ responses: [String?]) {
        remaining = responses
    }

    func next() -> String? {
        remaining.isEmpty ? nil : remaining.removeFirst()
    }
}
