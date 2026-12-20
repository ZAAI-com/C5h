import Foundation
import SwiftUI
import C5hCore
import C5hStore

struct SettingsView: View {
    @Environment(AppEnvironment.self) private var appEnv
    @State private var collection = false
    @State private var heartbeat: HelperHeartbeat?
    @State private var helperHealth = HelperHealthEvaluation(
        status: .neverSeen,
        lastSeenAt: nil,
        ageSeconds: nil,
        pid: nil
    )
    @State private var registration = HelperRegistrationService()
    #if DEBUG
    @State private var devRunner = HelperDevModeRunner()
    #endif

    var body: some View {
        Form {
            Section("Local history") {
                Button("Data Collection and Accounts…") { collection = true }
                    .sheet(isPresented: $collection) {
                        if let db = appEnv.database {
                            CollectionView(store: HistoryStore(db))
                                .frame(width: 780, height: 660)
                                .toolbar { Button("Done") { collection = false } }
                        }
                    }
                Text("Choose what to archive, check live sources and manage account profiles.")
                    .foregroundStyle(.secondary)
            }
            Section("Paths") {
                pathRow("Application Support", url: appEnv.paths?.appSupportDirectory) { url in
                    openFolder(url)
                }
                pathRow("Logs", url: appEnv.paths?.logsDirectory) { url in
                    openFolder(url)
                }
                pathRow("Command run logs", url: appEnv.paths?.commandRunsDirectory) { url in
                    openFolder(url)
                }
                pathRow("Database", url: appEnv.paths?.databaseURL, actionTitle: "Reveal in Finder") { url in
                    revealInFinder(url)
                }
            }
            Section("LaunchAgent") {
                LabeledContent("Registration", value: registration.status.label)
                if case .error(let message) = registration.status {
                    Label(message, systemImage: "exclamationmark.octagon.fill")
                        .font(C5hTypography.captionFont)
                        .foregroundStyle(.red)
                } else if registration.status == .unsupported {
                    Text("Debug builds use the debug subprocess runner below. LaunchAgent registration is for signed Release builds.")
                        .font(C5hTypography.captionFont)
                        .foregroundStyle(C5hColors.fgTertiary)
                }
                HStack {
                    Button("Refresh status") { registration.refresh() }
                        .buttonStyle(.glass)
                    Button("Register") { registration.register() }
                        .buttonStyle(.glass)
                        .disabled(registration.status == .unsupported)
                    Button("Unregister") { Task { await registration.unregister() } }
                        .buttonStyle(.glass)
                        .disabled(registration.status == .unsupported)
                    Button("Open Login Items…") { openLoginItemsSettings() }
                        .buttonStyle(.glass)
                }
            }
            Section("Helper health") {
                LabeledContent("Status", value: helperHealth.status.label)
                if let message = helperHealthMessage {
                    Label(message, systemImage: helperHealth.status.systemImage)
                        .font(C5hTypography.captionFont)
                        .foregroundStyle(helperHealth.status.messageStyle)
                }
                if helperHealth.outdated {
                    Label(
                        "The running helper is an older build than the one on disk. Restart the helper to load the latest code.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(C5hTypography.captionFont)
                    .foregroundStyle(.orange)
                }
                LabeledContent("Last seen", value: lastSeenLabel)
                LabeledContent("Helper version", value: heartbeat?.helperVersion ?? "Unavailable")
                LabeledContent("PID", value: helperHealth.pid.map(String.init) ?? "Unavailable")
                HStack {
                    Button("Refresh") { Task { await reloadHeartbeat() } }
                        .buttonStyle(.glass)
                    Button("Restart helper") { Task { await restartHelper() } }
                        .buttonStyle(.glass)
                }
            }
            #if DEBUG
            Section("Debug subprocess runner") {
                LabeledContent("Running", value: devRunner.isRunning ? "yes" : "no")
                if let err = devRunner.lastError {
                    Text(err).font(C5hTypography.captionFont).foregroundStyle(.red)
                }
                HStack {
                    Button("Start") { devRunner.start() }
                        .buttonStyle(.glass)
                    Button("Stop") { devRunner.stop() }
                        .buttonStyle(.glass)
                }
                Text("Build the helper first: swift build --package-path Packages/C5hHelper")
                    .font(C5hTypography.captionFont)
                    .foregroundStyle(C5hColors.fgTertiary)
            }
            #endif
            Section("Time zone") {
                LabeledContent("Identifier", value: TimeZone.current.identifier)
                LabeledContent("Abbreviation", value: TimeZone.current.abbreviation() ?? "Unavailable")
                LabeledContent("Offset", value: timeZoneOffsetLabel)
                Text("Read-only, follows your system time zone. New windows are tagged with this zone at creation.")
                    .font(C5hTypography.captionFont)
                    .foregroundStyle(C5hColors.fgTertiary)
            }
            Section("Bundle") {
                LabeledContent("Bundle id", value: Bundle.main.bundleIdentifier ?? "Unavailable")
                LabeledContent("Version", value: bundleValue("CFBundleShortVersionString", fallback: "Unavailable"))
                LabeledContent("Build number", value: bundleValue("CFBundleVersion", fallback: "Unavailable"))
                LabeledContent("Build time", value: buildTimeLabel)
                LabeledContent("Source revision", value: sourceRevisionLabel)
            }
            Section("Updates") {
                if appEnv.updaterService.isEnabled {
                    @Bindable var updaterService = appEnv.updaterService
                    Toggle("Automatically check for updates", isOn: $updaterService.automaticallyChecksForUpdates)
                    Toggle("Automatically download and install updates", isOn: $updaterService.automaticallyDownloadsUpdates)
                        .disabled(!updaterService.automaticallyChecksForUpdates)
                    LabeledContent("Last checked", value: lastUpdateCheckLabel)
                    Button("Check for Updates…") { updaterService.checkForUpdates() }
                        .buttonStyle(.glass)
                        .disabled(!updaterService.canCheckForUpdates)
                    Text("Updates download in the background and install when you quit C5h.")
                        .font(C5hTypography.captionFont)
                        .foregroundStyle(C5hColors.fgTertiary)
                } else {
                    Text("Automatic updates are unavailable in this build.")
                        .font(C5hTypography.captionFont)
                        .foregroundStyle(C5hColors.fgTertiary)
                }
            }
            Section("Logs maintenance") {
                Button("Sweep logs older than 30 days") {
                    Task { await sweepLogs(policy: .thirtyDays) }
                }
                .buttonStyle(.glass)
                Button("Sweep logs older than 7 days") {
                    Task { await sweepLogs(policy: .sevenDays) }
                }
                .buttonStyle(.glass)
                if let result = lastSweepResult {
                    Text("Removed \(result.removedFileCount) files (\(result.freedBytes) bytes)")
                        .font(C5hTypography.captionFont)
                        .foregroundStyle(C5hColors.fgSecondary)
                }
            }
            Section("Diagnostics") {
                Button("Export debug bundle…") {
                    Task { await exportDebugBundle() }
                }
                .buttonStyle(.glass)
                if let path = lastExportedBundlePath, !path.isEmpty {
                    Text("Saved to \(path)")
                        .font(C5hTypography.captionFont)
                        .foregroundStyle(C5hColors.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else if let err = lastExportError, !err.isEmpty {
                    Text("Export failed: \(err)")
                        .font(C5hTypography.captionFont)
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text("Settings")
                    .font(.title3.weight(.semibold))
                    .padding(.horizontal, C5hSpacing.sm)
            }
        }
        .task {
            // Re-sync the update toggles in case Sparkle's own alert UI
            // changed the underlying defaults since the mirrors were read.
            appEnv.updaterService.refreshFromUpdater()
            await reloadHeartbeat()
        }
    }

    @State private var lastSweepResult: LogRetentionResult?
    @State private var lastExportedBundlePath: String?
    @State private var lastExportError: String?

    private func pathRow(
        _ title: String,
        url: URL?,
        actionTitle: String = "Open in Finder",
        action: @escaping (URL) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: C5hSpacing.xs) {
            HStack(spacing: C5hSpacing.sm) {
                Text(title)
                Spacer(minLength: C5hSpacing.sm)
                Button(actionTitle) {
                    if let url {
                        action(url)
                    }
                }
                .buttonStyle(.glass)
                .disabled(url == nil)
            }
            Text(url?.path ?? "Unavailable")
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
    }

    private var timeZoneOffsetLabel: String {
        let seconds = TimeZone.current.secondsFromGMT()
        let sign = seconds >= 0 ? "+" : "-"
        let abs = Swift.abs(seconds)
        let h = abs / 3600
        let m = (abs % 3600) / 60
        return String(format: "GMT%@%02d:%02d", sign, h, m)
    }

    private var buildTimeLabel: String {
        let raw = bundleValue("C5hBuildTime", fallback: "Unavailable")
        guard raw != "Unavailable" else { return raw }

        let parser = ISO8601DateFormatter()
        if let date = parser.date(from: raw) {
            return date.formatted(date: .abbreviated, time: .standard)
        }
        return raw
    }

    private var sourceRevisionLabel: String {
        let commit = bundleValue("C5hGitCommit", fallback: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !commit.isEmpty, commit != "-" else { return "-" }

        let isDirty = bundleValue("C5hGitDirty", fallback: "NO")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased() == "YES"
        return isDirty ? "\(commit)-dirty" : commit
    }

    private func bundleValue(_ key: String, fallback: String) -> String {
        guard let value = Bundle.main.infoDictionary?[key] as? String,
              !value.isEmpty
        else {
            return fallback
        }
        return value
    }

    private var lastUpdateCheckLabel: String {
        appEnv.updaterService.lastUpdateCheckDate.map(\.c5hDateTime) ?? "Never"
    }

    private var lastSeenLabel: String {
        guard let lastSeenAt = helperHealth.lastSeenAt else { return "Unavailable" }
        let formatted = lastSeenAt.c5hDateTime
        guard let ageSeconds = helperHealth.ageSeconds else { return formatted }
        return "\(formatted) (\(durationLabel(seconds: ageSeconds)) ago)"
    }

    private var helperHealthMessage: String? {
        switch helperHealth.status {
        case .neverSeen:
            "No helper heartbeat has been recorded yet."
        case .running:
            nil
        case .stale:
            "Last heartbeat is older than \(Int(HelperHealthEvaluator.defaultStaleAfterSeconds)) seconds."
        case .stopped:
            "The last heartbeat is fresh, but its process is no longer running."
        case .unknown:
            "The last heartbeat is fresh, but it did not record a PID."
        }
    }

    private func durationLabel(seconds: TimeInterval) -> String {
        let seconds = max(0, Int(seconds.rounded()))
        if seconds < 60 {
            return "\(seconds)s"
        }
        let minutes = seconds / 60
        if minutes < 60 {
            return "\(minutes)m"
        }
        let hours = minutes / 60
        if hours < 24 {
            return "\(hours)h"
        }
        return "\(hours / 24)d"
    }

    private func openFolder(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    private func openLoginItemsSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    private func revealInFinder(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func sweepLogs(policy: LogRetentionPolicy) async {
        guard let dir = appEnv.paths?.commandRunsDirectory else { return }
        do {
            let result = try LogRetentionSweeper.sweep(directory: dir, policy: policy)
            lastSweepResult = result
        } catch {
            lastSweepResult = nil
        }
    }

    private func exportDebugBundle() async {
        guard let paths = appEnv.paths else { return }
        let exporter = DebugBundleExporter(appPaths: paths)
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("c5h-debug-\(Int(Date().timeIntervalSince1970)).zip")
        do {
            try await exporter.export(to: dest)
            lastExportedBundlePath = dest.path
            lastExportError = nil
            NSWorkspace.shared.activateFileViewerSelecting([dest])
        } catch {
            lastExportedBundlePath = nil
            lastExportError = error.localizedDescription
        }
    }

    /// Restarts the helper so the running process becomes the current build.
    /// Debug uses the dev subprocess runner; Release terminates the LaunchAgent
    /// helper (relaunched by launchd `KeepAlive`). Refreshes health afterward once
    /// the new process has had a moment to write its first heartbeat.
    private func restartHelper() async {
        #if DEBUG
        devRunner.stop()
        devRunner.start()
        #else
        // Only signal a PID that is actually alive; for stopped/stale states the
        // heartbeat PID is dead, so pass nil and let restart() register instead.
        let runningPID = helperHealth.status == .running ? helperHealth.pid : nil
        registration.restart(runningPID: runningPID)
        #endif
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        await reloadHeartbeat()
    }

    private func reloadHeartbeat() async {
        guard let repo = appEnv.helperHeartbeatRepository else { return }
        let latest = try? await repo.latest()
        heartbeat = latest
        var expectedBinaryModifiedAt: Date?
        #if DEBUG
        expectedBinaryModifiedAt = devRunner.expectedBinaryModifiedAt
        #endif
        helperHealth = HelperHealthEvaluator().evaluate(
            heartbeat: latest.map {
                HelperHeartbeatEvidence(startedAt: $0.startedAt, lastSeenAt: $0.lastSeenAt, pid: $0.pid)
            },
            now: .now,
            expectedBinaryModifiedAt: expectedBinaryModifiedAt,
            isProcessAlive: { ProcessLivenessChecker.isAlive(pid: $0) }
        )
    }

}

private extension HelperHealthStatus {
    var label: String {
        switch self {
        case .neverSeen: "Never seen"
        case .running: "Running"
        case .stale: "Stale"
        case .stopped: "Stopped"
        case .unknown: "Unknown"
        }
    }

    var systemImage: String {
        switch self {
        case .neverSeen: "questionmark.circle.fill"
        case .running: "checkmark.circle.fill"
        case .stale: "clock.badge.exclamationmark.fill"
        case .stopped: "xmark.circle.fill"
        case .unknown: "exclamationmark.triangle.fill"
        }
    }

    var messageStyle: Color {
        switch self {
        case .neverSeen, .unknown:
            C5hColors.fgTertiary
        case .running:
            C5hColors.fgSecondary
        case .stale, .stopped:
            .orange
        }
    }
}
