import Foundation
import Observation
import C5hCore
import C5hStore

@Observable
@MainActor
final class WeekCalendarViewModel {
    private(set) var chosen = [ProviderID: AgentProfile]()
    private var isolated = [ProviderID: Database]()

    func select(_ p: AgentProfile, store: HistoryStore) async {
        do {
            isolated[p.agent] = p.id == p.agent.rawValue ? nil : try await store.usageDatabase(p)
            chosen[p.agent] = p
            selection = nil
            await reload()
        } catch { lastError = error.localizedDescription }
    }

    var weekStart: Date
    var planned: [PlannedWindow] = []
    var actual: [ActualWindow5h] = []
    var usageHistories: [ProviderID: UsageHistorySeries] = [:]
    var resetEvents: [ProviderID: [UsageResetEvent]] = [:]
    /// Weekly display segments overlapping the week, clipped
    /// where a later same-provider window started.
    var weeklySegments: [ActualWindow7dDisplaySegment] = []
    var selection: CalendarSelection?
    var lastError: String?
    /// Bumped per `reload` call so a superseded reload drops its result.
    private var loadGeneration = 0

    private let plannedRepo: any PlannedWindowRepository
    private let actual5hRepo: any ActualWindow5hRepository
    private let actual7dRepo: (any ActualWindow7dRepository)?
    private let usageSnapshotRepo: (any UsageSnapshotRepository)?

    init(
        weekStart: Date,
        plannedRepository: any PlannedWindowRepository,
        actual5hRepository: any ActualWindow5hRepository,
        actual7dRepository: (any ActualWindow7dRepository)? = nil,
        usageSnapshotRepository: (any UsageSnapshotRepository)? = nil
    ) {
        self.weekStart = Self.startOfWeek(for: weekStart)
        self.plannedRepo = plannedRepository
        self.actual5hRepo = actual5hRepository
        self.actual7dRepo = actual7dRepository
        self.usageSnapshotRepo = usageSnapshotRepository
    }

    static func startOfWeek(for date: Date) -> Date {
        let cal = Calendar(identifier: .iso8601)
        let comps = cal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
        return cal.date(from: comps) ?? cal.startOfDay(for: date)
    }

    var days: [Date] {
        (0..<7).compactMap {
            Calendar.current.date(byAdding: .day, value: $0, to: weekStart)
        }
    }

    func reload() async {
        // Reloads run as unstructured tasks (appear, week navigation, DB
        // changes), so a superseded one must not commit over a newer week.
        loadGeneration += 1
        let generation = loadGeneration
        let start = weekStart
        let interval = DateInterval(
            start: start,
            end: Calendar.current.date(byAdding: .day, value: 7, to: start) ?? start
        )
        // Fetched concurrently and shown together: shown as each arrived, a
        // freshly opened week drew its blocks before the usage labels that
        // come from the histories.
        async let fetchedWeekly = fetchWeeklySegments(for: interval)
        async let fetchedHistories = fetchUsageHistories(weekStart: start)
        let windows: Result<(planned: [PlannedWindow], actual: [ActualWindow5h]), any Error>
        do {
            async let p = plannedRepo.fetchWindows(for: interval)
            async let a = actual5hRepo.fetchWindows(for: interval)
            let fetchedPlanned = try await p.filter {
                !$0.status.isTerminal && ($0.profileID ?? $0.providerID.rawValue) == (chosen[$0.providerID]?.id ?? $0.providerID.rawValue)
            }
            // Only the logged-in account's windows (see AccountScope).
            let scopes = await usageSnapshotRepo?.accountScopes() ?? ProviderAccountScopes()
            var current = try await scopes.filter(a).filter { isolated[$0.providerID] == nil }
            for (_, db) in isolated {
                current += try await GRDBActualWindow5hRepository(database: db).fetchWindows(for: interval)
            }
            windows = .success((fetchedPlanned, current))
        } catch {
            windows = .failure(error)
        }
        let weekly = await fetchedWeekly
        let histories = await fetchedHistories
        guard generation == loadGeneration else { return }

        // Assign only when changed so a coarse change signal (which can fire
        // for a different week) doesn't re-render and restart block animations.
        switch windows {
        case .success(let fetched):
            if self.planned != fetched.planned { self.planned = fetched.planned }
            if self.actual != fetched.actual { self.actual = fetched.actual }
            self.lastError = nil
        case .failure(let error):
            self.lastError = String(describing: error)
        }
        if let weekly, self.weeklySegments != weekly { self.weeklySegments = weekly }
        pruneSelectionIfNeeded()
        if let histories {
            if self.usageHistories != histories { self.usageHistories = histories }
            let detected = histories.mapValues { UsageResetDetector.detect(in: $0) }
            if self.resetEvents != detected { self.resetEvents = detected }
        }
    }

    /// Weekly segments to show for `interval`, `[]` when the fetch failed (so
    /// no segments computed for another week or account stay up), or nil when
    /// this view model has no weekly data source.
    private func fetchWeeklySegments(for interval: DateInterval) async -> [ActualWindow7dDisplaySegment]? {
        guard let actual7dRepo, let usageSnapshotRepo else { return nil }
        // Reach back one full weekly duration so a window that started before
        // the week is still clipped by a successor that also started earlier,
        // and ahead by one so a past week's last window still sees the
        // successor that started after the week (the same rows the next week's
        // view resolves against).
        let weekly = TimeInterval(ClaudeUsageStatus.sevenDayDurationSeconds)
        let lookback = DateInterval(
            start: interval.start.addingTimeInterval(-weekly),
            end: interval.end.addingTimeInterval(weekly)
        )
        guard let unscoped = try? await actual7dRepo.fetchWindows(for: lookback) else { return [] }
        var fetched = await usageSnapshotRepo.accountScopes().filter(unscoped).filter { isolated[$0.providerID] == nil }
        for (_, db) in isolated {
            fetched += (try? await GRDBActualWindow7dRepository(database: db).fetchWindows(for: lookback)) ?? []
        }
        return ActualWindow7dDisplayResolver
            .segments(for: fetched)
            .filter { $0.startAt < interval.end && $0.endAt > interval.start }
    }

    private func pruneSelectionIfNeeded() {
        guard let selection else { return }
        if !selectionOverlapsCurrentWeek(selection) {
            self.selection = nil
            return
        }
        switch selection {
        case .planned(let window):
            if !planned.contains(where: { $0.id == window.id }) {
                self.selection = nil
            }
        case .actual(let window):
            if !actual.contains(where: { $0.id == window.id }) {
                self.selection = nil
            }
        case .weekly(let window):
            if let refreshed = weeklySegments.first(where: { $0.id == window.id })?.window {
                if refreshed != window { self.selection = .weekly(refreshed) }
            } else {
                self.selection = nil
            }
        }
    }

    private func selectionOverlapsCurrentWeek(_ selection: CalendarSelection) -> Bool {
        let weekEnd = Calendar.current.date(byAdding: .day, value: 7, to: weekStart) ?? weekStart
        switch selection {
        case .planned(let window):
            return window.startAt < weekEnd && window.endAt > weekStart
        case .actual(let window):
            return window.startAt < weekEnd && window.endAt > weekStart
        case .weekly(let window):
            return window.startAt < weekEnd && window.endAt > weekStart
        }
    }

    func firstVisibleActual(
        visibleProviders: Set<ProviderID>,
        showActual: Bool
    ) -> ActualWindow5h? {
        guard showActual else { return nil }
        for day in days {
            for segment in actualDisplaySegments {
                guard visibleProviders.contains(segment.window.providerID) else { continue }
                guard CalendarPositioning.windowOverlaps(
                    start: segment.startAt,
                    durationSeconds: segment.durationSeconds,
                    day: day
                ) else { continue }
                return segment.window
            }
        }
        return nil
    }

    func firstVisibleWeekly(
        visibleProviders: Set<ProviderID>,
        showWeekly: Bool
    ) -> ActualWindow7d? {
        guard showWeekly else { return nil }
        return weeklySegments.first { visibleProviders.contains($0.window.providerID) }?.window
    }

    func firstVisiblePlanned(
        visibleProviders: Set<ProviderID>,
        showPlanned: Bool
    ) -> PlannedWindow? {
        guard showPlanned else { return nil }
        for day in days {
            for window in planned {
                guard visibleProviders.contains(window.providerID) else { continue }
                guard CalendarPositioning.windowOverlaps(
                    start: window.startAt,
                    durationSeconds: window.durationSeconds,
                    day: day
                ) else { continue }
                return window
            }
        }
        return nil
    }

    /// Usage histories around the week, or nil when this view model has no
    /// snapshot source. A provider whose load fails is left out.
    private func fetchUsageHistories(weekStart: Date) async -> [ProviderID: UsageHistorySeries]? {
        guard let repo = usageSnapshotRepo else { return nil }
        let weekEnd = Calendar.current.date(byAdding: .day, value: 7, to: weekStart) ?? weekStart
        let lookback = DateInterval(
            start: weekStart.addingTimeInterval(-7 * 24 * 60 * 60),
            end: weekEnd.addingTimeInterval(7 * 24 * 60 * 60)
        )
        var built: [ProviderID: UsageHistorySeries] = [:]
        for providerID in ProviderID.allCases {
            do {
                // One account per series (see DayCalendarViewModel).
                let repo: any UsageSnapshotRepository = isolated[providerID].map { GRDBUsageSnapshotRepository(database: $0) } ?? repo
                let scope = await repo.accountScope(providerID: providerID)
                let snapshots = try await scope.filter(repo.fetchInRange(
                    providerID: providerID,
                    interval: lookback
                ))
                built[providerID] = UsageHistorySeries(
                    providerID: providerID,
                    snapshots: snapshots
                )
            } catch {
                NSLog("WeekCalendarViewModel: usage history load failed for \(providerID.rawValue): \(error)")
            }
        }
        return built
    }

    func history(for providerID: ProviderID) -> UsageHistorySeries? {
        usageHistories[providerID]
    }

    var actualDisplaySegments: [ActualWindow5hDisplaySegment] {
        ActualWindow5hDisplayResolver.segments(
            for: actual,
            resetEvents: resetEvents.values.flatMap { $0 },
            histories: usageHistories
        )
    }

    /// The 5h reset event whose new window ends at `end` (±60s), used to mark the
    /// reset-derived window in the calendar.
    func fiveHourResetEvent(forWindowEndingAt end: Date, providerID: ProviderID) -> UsageResetEvent? {
        (resetEvents[providerID] ?? []).first { event in
            event.kind == .fiveHour && abs(event.newResetEnd.timeIntervalSince(end)) <= 60
        }
    }

    /// The reset event behind a selected actual window, surfaced in the inspector.
    func resetEvent(for selection: CalendarSelection) -> UsageResetEvent? {
        guard case let .actual(window) = selection else { return nil }
        return fiveHourResetEvent(forWindowEndingAt: window.endAt, providerID: window.providerID)
    }

    /// The displayed segment behind a selected weekly window, surfaced in the
    /// inspector so it can tell when a later window superseded it.
    func weeklySegment(for selection: CalendarSelection) -> ActualWindow7dDisplaySegment? {
        guard case let .weekly(window) = selection else { return nil }
        return weeklySegments.first { $0.id == window.id }
    }

    func goToPreviousWeek() {
        weekStart = Calendar.current.date(byAdding: .day, value: -7, to: weekStart) ?? weekStart
        selection = nil
    }

    func goToNextWeek() {
        weekStart = Calendar.current.date(byAdding: .day, value: 7, to: weekStart) ?? weekStart
        selection = nil
    }

    func delete(id: UUID) async throws {
        do {
            try await plannedRepo.deleteWithPendingPromptCleanup(id: id)
            lastError = nil
            await reload()
        } catch {
            lastError = String(describing: error)
            throw error
        }
    }
}
