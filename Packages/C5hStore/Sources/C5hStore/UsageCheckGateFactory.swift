import Foundation
import C5hCore

/// How far back the gate will look for a snapshot carrying a decodable window
/// boundary. The newest row is not always usable: a payload can fail to decode
/// (provider format change, truncated write), and discarding the boundary
/// entirely fails open, letting an expired window re-authorise a
/// quota-consuming probe. One window length plus the end margin covers every
/// boundary that can still be relevant at `now`.
private let snapshotBoundaryLookback =
    UsageCheckGate.preWindowQuietHorizon + UsageCheckGate.consumingProbeEndMargin

/// The account's snapshots within the lookback, newest first. Another login's
/// readings say nothing about the window this account (the one the probe
/// would run under) has open.
private func recentSnapshots(
    _ repository: any UsageSnapshotRepository,
    _ providerID: ProviderID,
    _ now: Date
) async throws -> [UsageSnapshot] {
    let snapshots = try await repository.fetchInRange(
        providerID: providerID,
        interval: DateInterval(
            start: now.addingTimeInterval(-snapshotBoundaryLookback),
            end: now
        )
    )
    let scope = await repository.accountScope(providerID: providerID)
    return scope.filter(snapshots).sorted { $0.capturedAt > $1.capturedAt }
}

/// Latest decodable 5h `windowEndsAt` for `providerID` within the lookback,
/// newest first. Falls back past undecodable rows instead of giving up on the
/// newest. A weekly-only reading normalizes to its weekly window
/// (`ClaudeUsageStatus.normalizedUsage`), which is no 5h boundary: when the
/// newest decodable reading is one, there is none.
private func latestSnapshotWindowEnd(
    _ repository: any UsageSnapshotRepository,
    _ providerID: ProviderID,
    _ now: Date
) async throws -> Date? {
    let newest = try await recentSnapshots(repository, providerID, now)
        .lazy
        .compactMap { UsageNormalizer.decode($0.normalizedJSON) }
        .first { $0.windowEndsAt != nil }
    guard let newest, !isWeeklyClass(newest) else { return nil }
    return newest.windowEndsAt
}

/// A normalized window a day or longer: a weekly limit, not a 5h one. The same
/// threshold keeps weekly rows out of the 5h window queries.
private func isWeeklyClass(_ usage: NormalizedUsage) -> Bool {
    guard let start = usage.windowStartedAt, let end = usage.windowEndsAt else { return false }
    return end.timeIntervalSince(start) >= TimeInterval(CodexUsageStatus.weeklyClassThresholdSeconds)
}

public extension UsageCheckGate {
    /// Resolve the configured CLI on each evaluation so a login or path
    /// change takes effect before the next automatic usage check.
    static func accountKeyLookup(
        appSettings: any AppSettingsRepository
    ) -> @Sendable (ProviderID) async -> String? {
        let resolver = DefaultCLIPathResolver()
        return { providerID in
            guard providerID.usageProbeConsumesQuota else { return nil }
            do {
                let path = try await appSettings.get(AppSettingsKeys.cliPath(for: providerID), as: String.self)
                guard let url = await resolver.resolveCLI(
                    named: providerID.executableName, configuredPath: path
                ) else { return nil }
                return await ProviderAccountIdentity.lookup(providerID: providerID, executableURL: url)()
            } catch {
                return nil
            }
        }
    }

    /// Builds a gate wired to the GRDB repositories. C5hCore defines the gate in
    /// terms of closures (it can't depend on C5hStore), so this connects those
    /// closures to the repository protocols. Shared by the app (dashboard,
    /// calendar) and the background helper so the per-provider "check when idle"
    /// rule is evaluated identically everywhere.
    static func make(
        appSettings: any AppSettingsRepository,
        actual5hRepository: any ActualWindow5hRepository,
        plannedWindowRepository: any PlannedWindowRepository,
        usageSnapshotRepository: any UsageSnapshotRepository,
        currentAccountKey: @escaping @Sendable (ProviderID) async -> String?,
        localActivityDetector: ClaudeLocalActivityDetector,
        profileID: String? = nil
    ) -> UsageCheckGate {
        @Sendable func refreshIntervalSeconds(for providerID: ProviderID) async -> TimeInterval {
            let stored = try? await appSettings.get(
                AppSettingsKeys.usageRefreshIntervalSeconds(for: providerID),
                as: Int.self
            )
            return TimeInterval(stored ?? AppSettingsKeys.defaultUsageRefreshIntervalSeconds)
        }

        return UsageCheckGate(
            collectionEnabled: { await appSettings.permitsQuota($0, profileID: profileID) },
            isIdleCheckEnabled: { providerID in
                let stored = (try? await appSettings.get(
                    AppSettingsKeys.checkUsageWhenIdle(for: providerID),
                    as: Bool.self
                )) ?? nil
                return stored ?? AppSettingsKeys.defaultCheckUsageWhenIdle
            },
            hasActiveWindow: { providerID, now, checkDate in
                // UsageCheckGate supplies a margin-adjusted check date for
                // quota-consuming providers and `now` for read-only probes. The
                // margin exists to stop a probe landing just after a window
                // expires, so it applies to the end bound only: a window that
                // has not started yet must not authorise a probe, or the gate
                // would open up to `consumingProbeEndMargin` early.
                // The repository's overlap predicate is strict (`start_at <
                // interval.end`), so the interval needs non-zero width or a
                // window starting exactly at `now` is missed. For a read-only
                // probe `checkDate == now`, hence the 1s floor.
                let windows = try await actual5hRepository.fetchWindows(
                    for: DateInterval(
                        start: now,
                        duration: max(1, checkDate.timeIntervalSince(now))
                    )
                )
                let scope = await usageSnapshotRepository.accountScope(providerID: providerID)
                return scope.filter(windows).contains {
                    $0.providerID == providerID
                        && $0.startAt <= now
                        && checkDate < $0.endAt
                }
            },
            hasPendingPlannedWindow: { providerID, now in
                let windows = try await plannedWindowRepository.fetchWindows(
                    for: DateInterval(start: now, duration: 1)
                )
                return windows.contains {
                    $0.providerID == providerID
                        && ($0.profileID ?? providerID.rawValue) == (profileID ?? providerID.rawValue)
                        && !$0.status.isTerminal
                        && $0.startAt <= now
                        && now < $0.endAt
                }
            },
            hasRecentLocalActivity: { providerID, now in
                // The detector reads Claude Code's session transcripts; other
                // providers have no local evidence source and fail closed.
                guard providerID == .claude else { return false }
                let refreshInterval = await refreshIntervalSeconds(for: providerID)
                // Activity stays valid proof of an open window for at least two
                // poll intervals (so activity between checks isn't missed) and
                // at least 15 minutes; beyond that, stale transcripts must not
                // reopen probing hours later.
                let lookback = max(2 * refreshInterval, 900)
                let floor = now.addingTimeInterval(-lookback)
                // Activity recorded inside an already-tracked window must not
                // count once that window ends, so the reference starts at the
                // latest recorded window end within the lookback.
                let overlapping = try await actual5hRepository.fetchWindows(
                    for: DateInterval(start: floor, end: now)
                )
                let scope = await usageSnapshotRepository.accountScope(providerID: providerID)
                let lastRecordedEnd = overlapping
                    .filter { $0.providerID == providerID }
                    // Transcripts carry no account: another login's expired
                    // window still retires activity written inside it, while
                    // its open window is ignored.
                    .filter { scope.includes($0.accountKey) || $0.endAt <= now }
                    .map(\.endAt)
                    .max()
                // A snapshot can outlive its corresponding row when upgrading
                // from older 0%-usage behavior, or when snapshot persistence
                // succeeds before the row upsert fails. Once that snapshot's
                // window expires, its boundary must also retire transcripts
                // written inside the old window. Future ends remain governed by
                // the believed-active and expiring-window checks.
                let latestSnapshotEnd = try await latestSnapshotWindowEnd(
                    usageSnapshotRepository, providerID, now
                )
                let lastExpiredSnapshotEnd = latestSnapshotEnd.flatMap {
                    $0 <= now ? $0 : nil
                }
                let reference = [floor, lastRecordedEnd, lastExpiredSnapshotEnd]
                    .compactMap { $0 }
                    .max() ?? floor
                // The gate itself may be evaluated every helper tick so newly
                // active/planned DB state is noticed promptly. Cache only this
                // recursive filesystem leaf at the user's refresh cadence.
                return await localActivityDetector.hasActivity(
                    since: reference,
                    now: now,
                    minimumRescanInterval: refreshInterval
                )
            },
            isBelievedActiveFromSnapshot: { providerID, checkDate, consumesQuota in
                // Only Codex and trusted weekly-only Claude can use a week
                // in progress to keep checking with idle checks disabled.
                if !consumesQuota {
                    let newest = try await recentSnapshots(
                        usageSnapshotRepository, providerID, checkDate
                    ).first
                    guard let newest, let weeklyEnd = ProviderUsageLimits.openWeeklyOnlyWindowEnd(of: newest) else {
                        return false
                    }
                    return weeklyEnd > checkDate
                }
                // Believed-active fallback for consuming providers: a window
                // whose usage rounds to 0% never produces a recorded row
                // (UsageFetcher drops idle-looking reports), but the latest
                // snapshot's reported window end still marks it as open. The
                // gate supplies the same margin-adjusted boundary used for
                // recorded windows.
                guard let windowEndsAt = try await latestSnapshotWindowEnd(
                    usageSnapshotRepository, providerID, checkDate
                ) else {
                    return false
                }
                return windowEndsAt > checkDate
            },
            hasUpcomingPlannedWindow: { providerID, now in
                // Pre-window quiet period lookup: any non-terminal planned
                // window starting inside (now, now + horizon). The repository
                // overlap query is half-open on start_at, so a window starting
                // exactly at the horizon does not suppress.
                let windows = try await plannedWindowRepository.fetchWindows(
                    for: DateInterval(
                        start: now,
                        duration: UsageCheckGate.preWindowQuietHorizon
                    )
                )
                return windows.contains {
                    $0.providerID == providerID
                        && ($0.profileID ?? providerID.rawValue) == (profileID ?? providerID.rawValue)
                        && !$0.status.isTerminal
                        && $0.startAt > now
                }
            },
            isSnapshotWindowExpiring: { providerID, now in
                // Mirror of isBelievedActiveFromSnapshot: true when the latest
                // snapshot's reported window end falls inside the final
                // `consumingProbeEndMargin`. shouldCheck uses this to suppress the
                // local-activity fallback in the expiring tail so C5h's own probe
                // cannot land its startup request after expiry and anchor a fresh
                // window.
                guard providerID.usageProbeConsumesQuota,
                      let windowEndsAt = try await latestSnapshotWindowEnd(
                        usageSnapshotRepository, providerID, now
                      )
                else {
                    return false
                }
                return windowEndsAt > now
                    && windowEndsAt <= now.addingTimeInterval(
                        UsageCheckGate.consumingProbeEndMargin
                    )
            },
            isWeeklyOnly: { providerID, now in
                let interval = await refreshIntervalSeconds(for: providerID)
                let duration = weeklyOnlyTrustDuration(refreshInterval: interval)
                let cutoff = now.addingTimeInterval(-duration)
                // The range includes its start. At the exact cutoff trust
                // has expired. Never skip a decisive but untagged reading.
                guard let reading = try? await usageSnapshotRepository.latestLimitReading(
                    providerID: providerID, since: cutoff, through: now
                ) else { return false }
                guard reading.snapshot.capturedAt > cutoff,
                      reading.limits.isWeeklyOnly,
                      let key = reading.snapshot.accountKey else { return false }
                // Only a candidate for free polling warrants starting the CLI.
                return await currentAccountKey(providerID) == key
            }
        )
    }
}
