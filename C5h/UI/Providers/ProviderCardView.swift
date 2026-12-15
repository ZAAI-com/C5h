import SwiftUI
import C5hCore

struct ProviderCardView: View {
    let id: ProviderID
    let status: ProviderStatus?
    let configuredPath: String
    let wakePrompt: String
    let refreshIntervalSeconds: Int
    let checkWhenIdle: Bool
    let usageCheck: ProviderUsageCheck?
    /// Limits the latest usage check reported; nil before the first check.
    /// Either provider can have a 5-hour window or not, by subscription.
    let usageLimits: ProviderUsageLimits?
    let isStatusLoading: Bool
    let isUsageLoading: Bool
    let isPromptFiring: Bool
    let promptFireDetail: String?
    let onVersion: () -> Void
    let onAuthStatus: () -> Void
    let onUsage: () -> Void
    let onFirePrompt: () -> Void
    let onSetPath: (String) -> Void
    let onClearPath: () -> Void
    let onSetWakePrompt: (String) -> Void
    let onSetRefreshInterval: (Int) -> Void
    let onSetCheckWhenIdle: (Bool) -> Void

    @State private var pathDraft: String = ""
    @State private var wakePromptDraft: String = ""
    @FocusState private var wakePromptFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: C5hSpacing.md) {
            header
            Divider()
            section("Status") {
                statusGrid
            }
            Divider()
            section("Settings") {
                settings
            }
            Divider()
            section("Commands") {
                commands
            }
        }
        .padding(C5hSpacing.lg)
        // LEVEL 2 — Material content card with a thin brand-tinted stroke
        // for identity. Action buttons inside stay glass.
        .background(.regularMaterial, in: C5hShape.rect(C5hRadius.l))
        .overlay {
            C5hShape.rect(C5hRadius.l)
                .strokeBorder(brandColor.opacity(0.15), lineWidth: 1)
        }
        .onAppear {
            pathDraft = configuredPath
            wakePromptDraft = wakePrompt
        }
        .onChange(of: configuredPath) { _, newValue in pathDraft = newValue }
        .onChange(of: wakePrompt) { _, newValue in
            if !wakePromptFocused { wakePromptDraft = newValue }
        }
        .onChange(of: wakePromptFocused) { _, isFocused in
            if !isFocused, wakePromptDraft != wakePrompt {
                onSetWakePrompt(wakePromptDraft)
            }
        }
    }

    private var settings: some View {
        Grid(alignment: .leading, horizontalSpacing: C5hSpacing.lg, verticalSpacing: 6) {
            GridRow {
                Text("CLI path")
                    .font(C5hTypography.captionFont)
                    .foregroundStyle(C5hColors.fgSecondary)
                HStack(spacing: C5hSpacing.sm) {
                    TextField("/usr/local/bin/\(id.rawValue)", text: $pathDraft)
                        .textFieldStyle(.roundedBorder)
                    Button("Save") {
                        onSetPath(pathDraft.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    .buttonStyle(.glass)
                    Button("Clear") {
                        pathDraft = ""
                        onClearPath()
                    }
                    .buttonStyle(.glass)
                }
            }
            GridRow {
                Text("Wake prompt")
                    .font(C5hTypography.captionFont)
                    .foregroundStyle(C5hColors.fgSecondary)
                TextField(
                    AppSettingsKeys.defaultWakePromptFallback,
                    text: $wakePromptDraft,
                    prompt: Text(AppSettingsKeys.defaultWakePromptFallback)
                )
                .textFieldStyle(.roundedBorder)
                .focused($wakePromptFocused)
                .onSubmit { wakePromptFocused = false }
            }
            GridRow {
                Text("Limits")
                    .font(C5hTypography.captionFont)
                    .foregroundStyle(C5hColors.fgSecondary)
                Text(limitsDisplay)
                    .font(C5hTypography.captionFont)
            }
            GridRow {
                Text("Refresh rate")
                    .font(C5hTypography.captionFont)
                    .foregroundStyle(C5hColors.fgSecondary)
                Picker("", selection: refreshIntervalBinding) {
                    Text("1 minute").tag(60)
                    Text("5 minutes").tag(300)
                    Text("15 minutes").tag(900)
                    Text("30 minutes").tag(1800)
                    Text("1 hour").tag(3600)
                }
                .labelsHidden()
                .accessibilityLabel("Refresh rate")
                .fixedSize()
            }
            GridRow {
                Text("Check when idle")
                    .font(C5hTypography.captionFont)
                    .foregroundStyle(C5hColors.fgSecondary)
                Toggle("", isOn: checkWhenIdleBinding)
                    .labelsHidden()
                    .accessibilityLabel("Check when idle")
            }
            GridRow {
                Color.clear.frame(width: 0, height: 0)
                Text(checkWhenIdleCaption)
                    .font(C5hTypography.captionFont)
                    .foregroundStyle(C5hColors.fgTertiary)
            }
        }
    }

    private var refreshIntervalBinding: Binding<Int> {
        Binding(get: { refreshIntervalSeconds }, set: { onSetRefreshInterval($0) })
    }

    private var checkWhenIdleBinding: Binding<Bool> {
        Binding(get: { checkWhenIdle }, set: { onSetCheckWhenIdle($0) })
    }

    /// The limits the subscription has, as the latest usage check reported.
    private var limitsDisplay: String {
        guard let usageLimits else { return "Known after the first usage check" }
        switch (usageLimits.hasFiveHourLimit, usageLimits.hasWeeklyLimit) {
        case (true, true): return "5-hour window and weekly"
        case (true, false): return "5-hour window"
        case (false, true): return "Weekly only, no 5-hour window"
        case (false, false): return "None reported"
        }
    }

    /// A subscription without a 5-hour window, as far as the latest usage
    /// check tells. Unknown counts as having one, the cautious reading.
    private var isWeeklyOnly: Bool {
        usageLimits?.isWeeklyOnly == true
    }

    /// Describes what the current "check when idle" setting does for this
    /// provider and subscription. A usage probe that consumes quota (Claude's
    /// drives the real CLI) would open a fresh 5-hour window on an idle account,
    /// so its idle checking is a read-only watch of local session files instead
    /// of a probe; a read-only probe (Codex's) simply polls. Without a 5-hour
    /// window there is none to open: the latest reading's weekly window counts
    /// as open (`isBelievedActiveFromSnapshot`) for a quota-consuming probe, and
    /// there are no recorded 5-hour windows to check during for a read-only
    /// one. The copy follows the toggle so it always describes the state the
    /// user is currently in.
    ///
    /// The planned-window allowance in `UsageCheckGate` requires the window to
    /// have started (`startAt <= now < endAt`), and for a quota-consuming probe
    /// an *upcoming* planned window actively suppresses checking over
    /// `preWindowQuietHorizon`. The copy must not promise checks in that
    /// run-up, which are skipped on purpose.
    private var checkWhenIdleCaption: String {
        let name = id.displayName
        switch (id.usageProbeConsumesQuota, isWeeklyOnly, checkWhenIdle) {
        case (true, false, true):
            return "C5h watches local \(name) session files (a read-only check) and probes usage only once a 5-hour window is already open. Idle checking never starts a new window."
        case (true, false, false):
            return "C5h checks \(name) usage only once a planned window has started, not before it. In the 5 hours leading up to a planned start C5h stays silent, so the wake prompt can open a full window."
        case (true, true, true):
            return "This plan has no 5-hour window for a usage check to start. C5h checks \(name) usage at the refresh rate until the weekly reset, except in the 5 hours before a planned window. After a reset or a long pause it waits for activity in local \(name) session files."
        case (true, true, false):
            return "This plan has no 5-hour window for a usage check to start. C5h checks \(name) usage at the refresh rate until the weekly reset, except in the 5 hours before a planned window. After a reset or a long pause it waits for a planned window to start."
        case (false, _, true):
            return "C5h polls \(name) usage even while idle. \(name)'s usage check is read-only, so it never starts a window."
        case (false, false, false):
            return "C5h checks \(name) usage only while a window is already running, whether it was planned or detected."
        case (false, true, false):
            return "C5h checks \(name) usage only while a planned window is running. This plan has no 5-hour windows to detect, so turn this on to keep the weekly reading fresh."
        }
    }

    private var header: some View {
        HStack(spacing: C5hSpacing.md) {
            Circle().fill(brandColor).frame(width: 10, height: 10)
            Text(id.displayName).font(C5hTypography.titleFont)
            Spacer()
            ProviderStatusBadge(state: healthState)
            if isStatusLoading || isUsageLoading { ProgressView().controlSize(.small) }
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: C5hSpacing.sm) {
            Text(title)
                .font(C5hTypography.captionFont)
                .foregroundStyle(C5hColors.fgSecondary)
            content()
        }
    }

    private var statusGrid: some View {
        Grid(alignment: .leading, horizontalSpacing: C5hSpacing.lg, verticalSpacing: 6) {
            row("Installed", installedText)
            row("CLI path", cliPathText)
            row("Version", status?.version ?? "—")
            row("Auth", authText)
            row("Last checked", status?.lastCheckedAt.formatted(date: .omitted, time: .standard) ?? "—")
            if let err = status?.errorMessage, !err.isEmpty {
                row("Latest error", err, valueColor: .red)
            }
        }
    }

    private var installedText: String {
        guard let installed = status?.isInstalled else { return "unknown" }
        return installed ? "yes" : "no"
    }

    private var authText: String {
        guard let auth = status?.isAuthenticated else { return "unknown" }
        return auth ? "yes" : "no"
    }

    private var cliPathText: String {
        if let path = status?.cliPath, !path.isEmpty { return path }
        if !configuredPath.isEmpty { return configuredPath }
        return "—"
    }

    private func row(_ label: String, _ value: String, valueColor: Color = C5hColors.foreground) -> some View {
        GridRow {
            Text(label).font(C5hTypography.captionFont).foregroundStyle(C5hColors.fgSecondary)
            Text(value)
                .font(C5hTypography.captionFont)
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private var commands: some View {
        VStack(alignment: .leading, spacing: C5hSpacing.sm) {
            commandRow(
                title: "Version",
                preview: Version.displayCommand(providerID: id),
                systemImage: "number",
                isRunning: isStatusLoading,
                isDisabled: isStatusLoading,
                action: onVersion
            )
            commandRow(
                title: "Auth status",
                preview: AuthStatus.displayCommand(providerID: id),
                systemImage: "person.badge.key",
                isRunning: isStatusLoading,
                isDisabled: isStatusLoading,
                action: onAuthStatus
            )
            commandRow(
                title: "Usage",
                preview: Usage.displayCommand(providerID: id),
                systemImage: "chart.line.uptrend.xyaxis",
                detail: usageDetail,
                isRunning: isUsageLoading,
                isDisabled: isUsageLoading,
                runHelp: id.usageProbeConsumesQuota && !isWeeklyOnly
                    ? "Run Usage now. If \(id.displayName) is idle, this starts a new 5-hour window."
                    : nil,
                action: onUsage
            )
            commandRow(
                title: "Prompt template",
                preview: Prompt.displayCommand(providerID: id, prompt: promptPreview),
                systemImage: "text.bubble",
                detail: promptFireDetail,
                isRunning: isPromptFiring,
                isDisabled: isPromptFiring,
                action: onFirePrompt
            )
        }
    }

    private func commandRow(
        title: String,
        preview: String,
        systemImage: String,
        detail: String? = nil,
        isRunning: Bool = false,
        isDisabled: Bool = false,
        runHelp: String? = nil,
        action: (() -> Void)? = nil
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: C5hSpacing.sm) {
            Label(title, systemImage: systemImage)
                .font(C5hTypography.captionFont)
                .frame(width: 120, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(preview)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let detail {
                    Text(detail)
                        .font(C5hTypography.captionFont)
                        .foregroundStyle(detail.contains("failed") ? .red : C5hColors.fgSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: C5hSpacing.sm)
            if isRunning {
                ProgressView().controlSize(.small)
            }
            if let action {
                Button(action: action) {
                    Label("Run", systemImage: "play.fill")
                }
                .labelStyle(.iconOnly)
                .help(runHelp ?? "Run \(title)")
                .buttonStyle(.glass)
                .disabled(isDisabled)
            }
        }
    }

    private var usageDetail: String? {
        guard let usageCheck else { return nil }
        if let err = usageCheck.errorMessage, !err.isEmpty {
            return "failed \(usageCheck.checkedAt.formatted(date: .omitted, time: .shortened)): \(err)"
        }

        var parts = ["checked \(usageCheck.checkedAt.formatted(date: .omitted, time: .shortened))"]
        if let pct = usageCheck.usedPercentage {
            parts.append("\(Int(pct.rounded()))% used")
        }
        for reading in BlockFormatters.orderedModels(usageCheck.modelSevenDay) {
            parts.append("\(BlockFormatters.modelSevenDayLabel(reading.model)) \(BlockFormatters.formatPercent(reading.used))")
        }
        if let end = usageCheck.windowEndsAt {
            // A weekly-only plan's window resets days away: name the day.
            let date: Date.FormatStyle.DateStyle = Calendar.current.isDateInToday(end) ? .omitted : .abbreviated
            parts.append("resets \(end.formatted(date: date, time: .shortened))")
        }
        return parts.joined(separator: " · ")
    }

    private var promptPreview: String {
        let trimmed = wakePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? AppSettingsKeys.defaultWakePromptFallback : trimmed
    }

    private var brandColor: Color {
        C5hColors.tintForProvider(id)
    }

    private var healthState: ProviderHealthState {
        guard let status else { return .unknown }
        return ProviderHealthState(from: status)
    }
}
