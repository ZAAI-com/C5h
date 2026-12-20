import Foundation
import C5hCore
import C5hStore

// The universal SwiftPM build treats main.swift as the executable entry point.
await HelperMain.main()

struct HelperMain {
    static func main() async {
        let helperBinaryURL = Bundle.main.executableURL
            ?? URL(fileURLWithPath: CommandLine.arguments.first ?? "")
        let helperVersion = HelperAppVersion.version(forHelperAt: helperBinaryURL)

        let appSupport: URL
        do {
            appSupport = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            ).appendingPathComponent("C5h", isDirectory: true)
            try FileManager.default.createDirectory(
                at: appSupport,
                withIntermediateDirectories: true
            )
        } catch {
            NSLog("C5hHelper: cannot create app support dir: \(error)")
            exit(1)
        }

        // Redirect stdout/stderr into the app's log directory so launchd doesn't
        // need StandardOutPath/StandardErrorPath (which can't expand ~).
        let helperLogsDir = appSupport.appendingPathComponent("logs", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: helperLogsDir, withIntermediateDirectories: true)
        } catch {
            NSLog("C5hHelper: cannot create logs dir at \(helperLogsDir.path): \(error)")
            exit(1)
        }
        // Keep the Debug helper's logs separate from the production helper's so a
        // dev build sharing the same data directory doesn't interleave log files.
        #if DEBUG
        let helperLabel = "com.zaai.c5h.debug.helper"
        #else
        let helperLabel = "com.zaai.c5h.helper"
        #endif
        guard freopen(helperLogsDir.appendingPathComponent("\(helperLabel).out.log").path, "a", stdout) != nil else {
            NSLog("C5hHelper: failed to redirect stdout to \(helperLogsDir.path)")
            exit(1)
        }
        guard freopen(helperLogsDir.appendingPathComponent("\(helperLabel).err.log").path, "a", stderr) != nil else {
            NSLog("C5hHelper: failed to redirect stderr to \(helperLogsDir.path)")
            exit(1)
        }

        NSLog("C5hHelper \(helperVersion) starting (pid \(getpid()))")
        if let sweptUsageProbes = try? ClaudeUsageProbeSweeper().sweepOrphanedUsageProbes(),
           sweptUsageProbes > 0 {
            NSLog("C5hHelper: swept \(sweptUsageProbes) orphaned Claude usage probe processes at startup")
        }
        let dbURL = appSupport.appendingPathComponent("c5h.sqlite")

        let database: Database
        do {
            database = try Database.open(at: dbURL)
        } catch {
            NSLog("C5hHelper: cannot open db: \(error)")
            exit(2)
        }

        let heartbeatRepo = GRDBHelperHeartbeatRepository(database: database)
        let scheduledRepo = GRDBScheduledPromptRepository(database: database)
        let actual5hRepo = GRDBActualWindow5hRepository(database: database)
        let actual7dRepo = GRDBActualWindow7dRepository(database: database)
        let plannedRepo = GRDBPlannedWindowRepository(database: database)
        let cmdRepo = GRDBCommandRunRepository(database: database)
        let usageRepo = GRDBUsageSnapshotRepository(database: database)
        let _ = try? await cmdRepo.sweepStaleRunning(message: "orphaned by helper restart")
        if let repaired = try? await scheduledRepo.reconcileLinkedPlannedWindowStatuses(), repaired > 0 {
            NSLog("C5hHelper: reconciled \(repaired) planned window statuses from scheduled prompts")
        }

        let logsDir = appSupport
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("command-runs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let logWriter = DiskLogWriter(baseDirectory: logsDir)
        let runner = CommandRunner(
            logWriter: logWriter,
            protectPrompts: true,
            onStart: { run in try await cmdRepo.create(run) },
            onComplete: { run in try await cmdRepo.update(run) }
        )
        let resolver = DefaultCLIPathResolver()
        let settingsRepo = GRDBAppSettingsRepository(database: database)

        let usageFetcher = UsageFetcher.make(
            usageSnapshotRepository: usageRepo,
            actual5hRepository: actual5hRepo,
            actual7dRepository: actual7dRepo
        )
        let driver = HelperSchedulerDriver(
            scheduledRepo: scheduledRepo,
            actual5hRepo: actual5hRepo,
            runner: runner,
            resolver: resolver,
            settingsRepo: settingsRepo,
            usageFetcher: usageFetcher,
            cmdRepo: cmdRepo,
            logWriter: logWriter,
            usageSnapshotRepo: usageRepo
        )
        let scheduler = SchedulerService(driver: driver)

        let usageRefresher = HelperUsageRefresher(
            resolver: resolver,
            settingsRepo: settingsRepo,
            fetcher: usageFetcher,
            cmdRepo: cmdRepo,
            logWriter: logWriter,
            actual5hRepo: actual5hRepo,
            plannedRepo: plannedRepo,
            usageSnapshotRepo: usageRepo
        )

        // Heartbeat + tick loop. Sleep 30s between iterations. Exit after a bounded
        // uptime so launchd (KeepAlive) relaunches a fresh process; this is the
        // periodic restart and also self-heals version skew after an app rebuild,
        // since the relaunch picks up the current bundle's helper binary.
        let startedAt = Date()
        while true {
            try? await heartbeatRepo.writeHeartbeat(
                version: helperVersion,
                pid: Int(getpid())
            )
            _ = await scheduler.tick(now: .now)
            await usageRefresher.tickIfDue(now: .now)
            if HelperRestartPolicy.shouldRestart(startedAt: startedAt, now: .now) {
                NSLog("C5hHelper \(helperVersion) exiting for periodic restart after \(Int(Date().timeIntervalSince(startedAt)))s uptime (pid \(getpid()))")
                exit(2)
            }
            try? await Task.sleep(nanoseconds: 30 * 1_000_000_000)
        }
    }
}

/// Polls each provider's usage on its own configured cadence so the "current 5h
/// window" we display stays accurate even when the main app isn't open. Honors
/// the per-provider "check when idle" setting via `UsageCheckGate`: when off, a
/// provider is skipped unless it has an active or pending planned window, and
/// Claude's quota-consuming probe additionally requires evidence that a window
/// is already open (otherwise the probe itself would open one).
actor HelperUsageRefresher {
    let resolver: any CLIPathResolving
    let settingsRepo: any AppSettingsRepository
    let fetcher: UsageFetcher
    let cmdRepo: any CommandRunRepository
    let logWriter: any FileLogWriting
    let gate: UsageCheckGate

    private var lastRefreshAt: [ProviderID: Date] = [:]
    private var lastSkipLogAt: [ProviderID: Date] = [:]

    init(
        resolver: any CLIPathResolving,
        settingsRepo: any AppSettingsRepository,
        fetcher: UsageFetcher,
        cmdRepo: any CommandRunRepository,
        logWriter: any FileLogWriting,
        actual5hRepo: any ActualWindow5hRepository,
        plannedRepo: any PlannedWindowRepository,
        usageSnapshotRepo: any UsageSnapshotRepository
    ) {
        self.resolver = resolver
        self.settingsRepo = settingsRepo
        self.fetcher = fetcher
        self.cmdRepo = cmdRepo
        self.logWriter = logWriter
        self.gate = UsageCheckGate.make(
            appSettings: settingsRepo,
            actual5hRepository: actual5hRepo,
            plannedWindowRepository: plannedRepo,
            usageSnapshotRepository: usageSnapshotRepo,
            currentAccountKey: UsageCheckGate.accountKeyLookup(appSettings: settingsRepo),
            localActivityDetector: .standard
        )
    }

    func tickIfDue(now: Date) async {
        for providerID in ProviderID.allCases {
            let interval = await intervalSeconds(for: providerID)
            if let last = lastRefreshAt[providerID], now.timeIntervalSince(last) < interval {
                continue
            }
            // Don't consume the interval when gated off: keep re-evaluating DB
            // evidence on the helper's 30-second ticks so a newly active or
            // planned window resumes promptly. Claude's recursive transcript
            // walk is cached separately at this provider's refresh cadence.
            guard await gate.shouldCheck(providerID: providerID, now: now) else {
                // Log gated-off consuming probes at the refresh cadence (the
                // gate re-evaluates every 30s tick) so overnight behavior is
                // verifiable without flooding the log.
                if providerID.usageProbeConsumesQuota,
                   lastSkipLogAt[providerID].map({ now.timeIntervalSince($0) >= interval }) ?? true {
                    lastSkipLogAt[providerID] = now
                    NSLog("C5hHelper: skipped \(providerID.rawValue) usage probe (gate closed)")
                }
                continue
            }
            if await refresh(providerID: providerID, now: now) {
                lastRefreshAt[providerID] = now
            }
        }
    }

    private func intervalSeconds(for providerID: ProviderID) async -> TimeInterval {
        let stored = (try? await settingsRepo.get(
            AppSettingsKeys.usageRefreshIntervalSeconds(for: providerID),
            as: Int.self
        )) ?? nil
        return TimeInterval(stored ?? AppSettingsKeys.defaultUsageRefreshIntervalSeconds)
    }

    /// Returns true when the provider's interval should be consumed. A lock
    /// collision means another process is already refreshing, so the helper
    /// should retry on the next tick instead of sleeping for the full interval.
    private func refresh(providerID: ProviderID, now: Date) async -> Bool {
        do {
            let configured = try? await settingsRepo.get(
                AppSettingsKeys.cliPath(for: providerID),
                as: String.self
            )
            guard let cliURL = await resolver.resolveCLI(
                named: providerID.executableName,
                configuredPath: configured
            ) else {
                return true
            }
            let snapshot: UsageSnapshot
            let repo = cmdRepo
            let writer = logWriter
            snapshot = await fetcher.reconciled(
                try await Usage.accountTagged(providerID: providerID, executableURL: cliURL).collect(
                    logWriter: writer,
                    onStart: { run in try await repo.create(run) },
                    onComplete: { run in try await repo.update(run) }
                )
            )
            try await fetcher.persistSnapshot(snapshot)
            if let window = try fetcher.derived5h(from: snapshot, now: now) {
                try await fetcher.upsertActualWindow5h(window, UsageFetcher.dedupTolerance)
            }
            if let window = try fetcher.derived7d(from: snapshot) {
                try await fetcher.upsertActualWindow7d(window, UsageFetcher.dedupTolerance)
            }
            return true
        } catch {
            if (error as? C5hError)?.isUsageRefreshAlreadyRunning == true {
                return false
            }
            NSLog("C5hHelper: usage refresh failed for \(providerID.rawValue): \(error)")
            return true
        }
    }
}

struct HelperSchedulerDriver: SchedulerDriver {
    let scheduledRepo: any ScheduledPromptRepository
    let actual5hRepo: any ActualWindow5hRepository
    let runner: any CommandRunning
    let resolver: any CLIPathResolving
    let settingsRepo: any AppSettingsRepository
    let usageFetcher: UsageFetcher
    let cmdRepo: any CommandRunRepository
    let logWriter: any FileLogWriting
    let usageSnapshotRepo: any UsageSnapshotRepository

    func fetchDuePrompts(now: Date) async throws -> [ScheduledPrompt] {
        try await scheduledRepo.fetchDuePrompts(now: now)
    }

    func claimAsRunning(id: UUID) async throws -> Bool {
        try await scheduledRepo.tryClaimAsRunning(id: id)
    }

    func markSucceeded(id: UUID) async throws {
        try await scheduledRepo.markSucceeded(id: id)
    }

    func markFailed(id: UUID, error: String) async throws {
        try await scheduledRepo.markFailed(id: id, error: error)
    }

    func markMissed(id: UUID) async throws {
        try await scheduledRepo.markMissed(id: id)
    }

    func trigger(prompt: ScheduledPrompt) async throws -> CommandRun {
        let cliURL = try await resolveCLI(for: prompt.providerID)
        return try await runner.run(Prompt(
            providerID: prompt.providerID,
            executableURL: cliURL,
            input: TriggerPromptInput(
                prompt: prompt.prompt,
                projectPath: prompt.projectPath,
                mode: .newSession
            )
        ).spec())
    }

    func resolveActualWindow(
        for providerID: ProviderID,
        commandRun: CommandRun
    ) async throws -> ActualWindow5h? {
        let actual5hRepo = actual5hRepo
        let settingsRepo = settingsRepo
        let cliResolver = resolver
        let cmdRepo = cmdRepo
        let logWriter = logWriter
        let usageSnapshotRepo = usageSnapshotRepo
        let resolver = ActiveWindowResolver(
            fetcher: usageFetcher,
            snapshotFetch: { providerID in
                let cliURL = try await Self.resolveCLIStandalone(
                    for: providerID,
                    settingsRepo: settingsRepo,
                    resolver: cliResolver
                )
                return try await Usage.accountTagged(providerID: providerID, executableURL: cliURL).collect(
                    logWriter: logWriter,
                    onStart: { run in try await cmdRepo.create(run) },
                    onComplete: { run in try await cmdRepo.update(run) }
                )
            },
            activeWindowFetch: { providerID, now in
                try await actual5hRepo.fetchActiveWindow(providerID: providerID, at: now)
            },
            updateActualWindow: { window in
                try await actual5hRepo.update(window)
            },
            awaitActiveWindow: { providerID, now in
                try await actual5hRepo.awaitActiveWindow(providerID: providerID, at: now)
            },
            triggerAttributionFetch: { commandRunID in
                try await cmdRepo.fetchAttributionEvidence(id: commandRunID)
            },
            latestSnapshotFetch: { providerID in
                try await usageSnapshotRepo.fetchLatest(providerID: providerID)
            }
        )
        return await resolver.resolveTriggeredWindow(
            providerID: providerID,
            commandRunID: commandRun.id,
            now: commandRun.startedAt
        )
    }

    private func resolveCLI(for providerID: ProviderID) async throws -> URL {
        try await Self.resolveCLIStandalone(
            for: providerID,
            settingsRepo: settingsRepo,
            resolver: resolver
        )
    }

    private static func resolveCLIStandalone(
        for providerID: ProviderID,
        settingsRepo: any AppSettingsRepository,
        resolver: any CLIPathResolving
    ) async throws -> URL {
        let key = AppSettingsKeys.cliPath(for: providerID)
        let configured = try await settingsRepo.get(key, as: String.self)
        guard let cliURL = await resolver.resolveCLI(
            named: providerID.executableName,
            configuredPath: configured
        ) else {
            throw C5hError.cliNotFound(providerID.executableName)
        }
        return cliURL
    }
}
