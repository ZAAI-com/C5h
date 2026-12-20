import Foundation
import Testing
@testable import C5hCore

@Suite("UsageCheckGate")
struct UsageCheckGateTests {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    @Test("Codex checks when idle-checking is enabled, without consulting local activity")
    func codexChecksWhenIdleEnabled() async {
        let gate = UsageCheckGate(
            isIdleCheckEnabled: { _ in true },
            hasActiveWindow: { _, _, _ in false },
            hasPendingPlannedWindow: { _, _ in false },
            hasRecentLocalActivity: { _, _ in
                Issue.record("Local activity must not be consulted for a read-only probe")
                return false
            }
        )
        #expect(await gate.shouldCheck(providerID: .codex, now: now))
    }

    @Test("Claude skips when idle-checking is enabled but no window or local activity exists")
    func claudeIdleOnWithoutWindowOrActivitySkips() async {
        // Regression test: the idle setting alone must never spawn Claude's
        // quota-consuming probe, or C5h chains 5h windows around the clock.
        let gate = makeGate(idleEnabled: true, hasActive: false, hasPending: false, hasActivity: false)
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
    }

    @Test("Claude checks when idle-checking is enabled and local activity exists")
    func claudeIdleOnWithLocalActivityChecks() async {
        let gate = makeGate(idleEnabled: true, hasActive: false, hasPending: false, hasActivity: true)
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("Claude with idle-checking off ignores local activity")
    func claudeIdleOffIgnoresLocalActivity() async {
        let gate = makeGate(idleEnabled: false, hasActive: false, hasPending: false, hasActivity: true)
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
    }

    @Test("Checks when idle-checking is off but an active window exists")
    func checksWithActiveWindow() async {
        let gate = makeGate(idleEnabled: false, hasActive: true, hasPending: false, hasActivity: false)
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("Active window short-circuits without consulting local activity")
    func activeWindowShortCircuitsLocalActivity() async {
        let gate = UsageCheckGate(
            isIdleCheckEnabled: { _ in true },
            hasActiveWindow: { _, _, _ in true },
            hasPendingPlannedWindow: { _, _ in false },
            hasRecentLocalActivity: { _, _ in
                Issue.record("Local activity must not be consulted when a window is active")
                return false
            }
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("Checks when idle-checking is off but a pending planned window exists")
    func checksWithPendingPlannedWindow() async {
        let gate = makeGate(idleEnabled: false, hasActive: false, hasPending: true, hasActivity: false)
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("Passes now into planned-window check")
    func passesNowIntoPlannedWindowCheck() async {
        let gate = UsageCheckGate(
            isIdleCheckEnabled: { _ in false },
            hasActiveWindow: { _, _, _ in false },
            hasPendingPlannedWindow: { _, checkDate in checkDate == now },
            hasRecentLocalActivity: { _, _ in false }
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("Applies the end margin only to quota-consuming active-window checks")
    func appliesMarginToActiveWindowCheckDate() async {
        let gate = UsageCheckGate(
            isIdleCheckEnabled: { _ in false },
            hasActiveWindow: { providerID, _, checkDate in
                switch providerID {
                case .claude:
                    checkDate == now.addingTimeInterval(UsageCheckGate.consumingProbeEndMargin)
                case .codex:
                    checkDate == now
                }
            },
            hasPendingPlannedWindow: { _, _ in false },
            hasRecentLocalActivity: { _, _ in false }
        )

        #expect(await gate.shouldCheck(providerID: .claude, now: now))
        #expect(await gate.shouldCheck(providerID: .codex, now: now))
    }

    @Test("Applies the same end margin to snapshot eligibility")
    func appliesMarginToSnapshotCheckDate() async {
        let gate = UsageCheckGate(
            isIdleCheckEnabled: { _ in false },
            hasActiveWindow: { _, _, _ in false },
            hasPendingPlannedWindow: { _, _ in false },
            hasRecentLocalActivity: { _, _ in false },
            isBelievedActiveFromSnapshot: { providerID, checkDate, consumesQuota in
                consumesQuota && providerID == .claude
                    && checkDate == now.addingTimeInterval(
                        UsageCheckGate.consumingProbeEndMargin
                    )
            }
        )

        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("Passes now into local-activity check")
    func passesNowIntoLocalActivityCheck() async {
        let gate = UsageCheckGate(
            isIdleCheckEnabled: { _ in true },
            hasActiveWindow: { _, _, _ in false },
            hasPendingPlannedWindow: { _, _ in false },
            hasRecentLocalActivity: { _, checkDate in checkDate == now }
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("Skips when idle-checking is off and there is no active or planned window")
    func skipsWhenIdleAndEmpty() async {
        let gate = makeGate(idleEnabled: false, hasActive: false, hasPending: false, hasActivity: false)
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
    }

    @Test("Gate is per provider: one provider's window does not enable another")
    func perProviderIsolation() async {
        // Idle checks off everywhere; only Claude has an active window.
        let gate = UsageCheckGate(
            isIdleCheckEnabled: { _ in false },
            hasActiveWindow: { providerID, _, _ in providerID == .claude },
            hasPendingPlannedWindow: { _, _ in false },
            hasRecentLocalActivity: { _, _ in false }
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
        #expect(await gate.shouldCheck(providerID: .codex, now: now) == false)
    }

    @Test("Fails closed: repo errors are treated as no window when idle checks are off")
    func failsClosedOnRepoError() async {
        struct Boom: Error {}
        let gate = UsageCheckGate(
            isIdleCheckEnabled: { _ in false },
            hasActiveWindow: { _, _, _ in throw Boom() },
            hasPendingPlannedWindow: { _, _ in throw Boom() },
            hasRecentLocalActivity: { _, _ in false }
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
    }

    @Test("Fails closed when local-activity evidence lookup throws")
    func failsClosedOnLocalActivityLookupError() async {
        struct Boom: Error {}
        let gate = UsageCheckGate(
            isIdleCheckEnabled: { _ in true },
            hasActiveWindow: { _, _, _ in false },
            hasPendingPlannedWindow: { _, _ in false },
            hasRecentLocalActivity: { _, _ in throw Boom() }
        )

        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
    }

    @Test("Quiet period suppresses Claude even with local activity and a believed-active snapshot")
    func quietPeriodSuppressesConsumingProbeBeforePlannedWindow() async {
        // The strongest possible pro-probe evidence must lose to the quiet
        // period: only a recorded active window or a planned window covering
        // now may probe during the run-up to a planned start.
        let gate = makeGate(
            idleEnabled: true,
            hasActive: false,
            hasPending: false,
            hasActivity: true,
            believedActive: true,
            hasUpcoming: true
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
    }

    @Test("Quiet period does not apply to read-only probes")
    func quietPeriodDoesNotApplyToReadOnlyProbes() async {
        let gate = makeGate(
            idleEnabled: true,
            hasActive: false,
            hasPending: false,
            hasActivity: false,
            believedActive: false,
            hasUpcoming: true
        )
        #expect(await gate.shouldCheck(providerID: .codex, now: now))
    }

    @Test("A recorded active window overrides the quiet period")
    func recordedActiveWindowOverridesQuietPeriod() async {
        let gate = makeGate(
            idleEnabled: false,
            hasActive: true,
            hasPending: false,
            hasActivity: false,
            believedActive: false,
            hasUpcoming: true
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("A planned window covering now overrides the quiet period")
    func plannedWindowCoveringNowOverridesQuietPeriod() async {
        // Probing resumes at the planned start even while the upcoming lookup
        // still sees later planned windows within the horizon.
        let gate = makeGate(
            idleEnabled: false,
            hasActive: false,
            hasPending: true,
            hasActivity: false,
            believedActive: false,
            hasUpcoming: true
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("Quiet-period lookup errors fail open")
    func quietPeriodLookupErrorFailsOpen() async {
        struct Boom: Error {}
        let gate = UsageCheckGate(
            isIdleCheckEnabled: { _ in true },
            hasActiveWindow: { _, _, _ in false },
            hasPendingPlannedWindow: { _, _ in false },
            hasRecentLocalActivity: { _, _ in false },
            isBelievedActiveFromSnapshot: { _, _, _ in true },
            hasUpcomingPlannedWindow: { _, _ in throw Boom() }
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("A believed-active snapshot allows probing regardless of the idle setting")
    func believedActiveSnapshotAllowsProbing() async {
        let gate = makeGate(
            idleEnabled: false,
            hasActive: false,
            hasPending: false,
            hasActivity: false,
            believedActive: true,
            hasUpcoming: false
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("An expiring snapshot window suppresses the consuming probe despite local activity")
    func expiringWindowSuppressesConsumingProbeDespiteLocalActivity() async {
        // The believed-active check already rejects a window inside its final
        // safety margin; local activity must not re-open probing in that tail,
        // where the probe could anchor a fresh window past the real expiry.
        let gate = makeGate(
            idleEnabled: true,
            hasActive: false,
            hasPending: false,
            hasActivity: true,
            believedActive: false,
            hasUpcoming: false,
            expiring: true
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
    }

    @Test("A recorded window in the end margin suppresses local activity")
    func recordedWindowInMarginSuppressesLocalActivity() async {
        let gate = UsageCheckGate(
            isIdleCheckEnabled: { _ in true },
            hasActiveWindow: { _, _, checkDate in checkDate == now },
            hasPendingPlannedWindow: { _, _ in false },
            hasRecentLocalActivity: { _, _ in true }
        )

        // The margin-adjusted lookup is false, but the second lookup sees that
        // the window is active at now and prevents local evidence reopening it.
        #expect(await gate.shouldCheck(providerID: .claude, now: now) == false)
    }

    @Test("Expiring-window suppression does not apply to read-only Codex")
    func expiringWindowDoesNotSuppressReadOnlyProbe() async {
        let gate = makeGate(
            idleEnabled: true,
            hasActive: false,
            hasPending: false,
            hasActivity: false,
            believedActive: false,
            hasUpcoming: false,
            expiring: true
        )
        #expect(await gate.shouldCheck(providerID: .codex, now: now))
    }

    @Test("Expiring-window lookup error falls open to the local-activity fallback")
    func expiringWindowLookupErrorFailsOpen() async {
        struct Boom: Error {}
        let gate = UsageCheckGate(
            isIdleCheckEnabled: { _ in true },
            hasActiveWindow: { _, _, _ in false },
            hasPendingPlannedWindow: { _, _ in false },
            hasRecentLocalActivity: { _, _ in true },
            isBelievedActiveFromSnapshot: { _, _, _ in false },
            hasUpcomingPlannedWindow: { _, _ in false },
            isSnapshotWindowExpiring: { _, _ in throw Boom() }
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    // MARK: - Weekly-only plans

    @Test("Weekly-only Claude polls while idle like a read-only probe")
    func weeklyOnlyClaudePollsWhileIdle() async {
        let gate = makeGate(
            idleEnabled: true,
            hasActive: false,
            hasPending: false,
            hasActivity: false,
            weeklyOnly: true
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("Weekly-only Claude with idle checking off checks only on window evidence")
    func weeklyOnlyClaudeIdleOff() async {
        let idle = makeGate(idleEnabled: false, hasActive: false, hasPending: false, hasActivity: true, weeklyOnly: true)
        #expect(await idle.shouldCheck(providerID: .claude, now: now) == false)

        // The newest reading's open weekly window (or a running planned window).
        let open = makeGate(idleEnabled: false, hasActive: false, hasPending: false, hasActivity: false, believedActive: true, weeklyOnly: true)
        #expect(await open.shouldCheck(providerID: .claude, now: now))
        let planned = makeGate(idleEnabled: false, hasActive: false, hasPending: true, hasActivity: false, weeklyOnly: true)
        #expect(await planned.shouldCheck(providerID: .claude, now: now))
    }

    @Test("Weekly-only Claude skips the quiet period and the expiring-tail suppression")
    func weeklyOnlyClaudeHasNoWindowToProtect() async {
        let upcoming = makeGate(
            idleEnabled: true,
            hasActive: false,
            hasPending: false,
            hasActivity: false,
            hasUpcoming: true,
            weeklyOnly: true
        )
        #expect(await upcoming.shouldCheck(providerID: .claude, now: now))

        let expiring = makeGate(
            idleEnabled: true,
            hasActive: false,
            hasPending: false,
            hasActivity: false,
            expiring: true,
            weeklyOnly: true
        )
        #expect(await expiring.shouldCheck(providerID: .claude, now: now))
    }

    @Test("Weekly-only Claude's snapshot check carries no end margin")
    func weeklyOnlyClaudeSnapshotCheckDateIsNow() async {
        let gate = UsageCheckGate(
            isIdleCheckEnabled: { _ in false },
            hasActiveWindow: { _, _, _ in false },
            hasPendingPlannedWindow: { _, _ in false },
            hasRecentLocalActivity: { _, _ in false },
            isBelievedActiveFromSnapshot: { _, checkDate, consumesQuota in
                !consumesQuota && checkDate == now
            },
            isWeeklyOnly: { providerID, date in providerID == .claude && date == now }
        )
        #expect(await gate.shouldCheck(providerID: .claude, now: now))
    }

    @Test("The plan lookup is skipped for read-only providers")
    func weeklyOnlyLookupSkippedForCodex() async {
        let lookups = CallCounter()
        let gate = UsageCheckGate(
            isIdleCheckEnabled: { _ in true },
            hasActiveWindow: { _, _, _ in false },
            hasPendingPlannedWindow: { _, _ in false },
            hasRecentLocalActivity: { _, _ in false },
            isWeeklyOnly: { _, _ in
                lookups.increment()
                return true
            }
        )
        #expect(await gate.shouldCheck(providerID: .codex, now: now))
        #expect(lookups.value == 0)
    }

    private func makeGate(
        idleEnabled: Bool,
        hasActive: Bool,
        hasPending: Bool,
        hasActivity: Bool,
        believedActive: Bool = false,
        hasUpcoming: Bool = false,
        expiring: Bool = false,
        weeklyOnly: Bool = false
    ) -> UsageCheckGate {
        UsageCheckGate(
            isIdleCheckEnabled: { _ in idleEnabled },
            hasActiveWindow: { _, _, _ in hasActive },
            hasPendingPlannedWindow: { _, _ in hasPending },
            hasRecentLocalActivity: { _, _ in hasActivity },
            isBelievedActiveFromSnapshot: { _, _, _ in believedActive },
            hasUpcomingPlannedWindow: { _, _ in hasUpcoming },
            isSnapshotWindowExpiring: { _, _ in expiring },
            isWeeklyOnly: { _, _ in weeklyOnly }
        )
    }
}

/// A thread-safe call counter for `@Sendable` test closures.
private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    func increment() { lock.withLock { count += 1 } }
}
