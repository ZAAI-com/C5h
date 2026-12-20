import C5hCore
import C5hStore
import SwiftUI

struct CollectionView: View {
    let store: HistoryStore
    @State private var profiles = [AgentProfile]()
    @State private var scope = "*"
    @State private var policy = CollectionPolicy()
    @State private var coverage = Coverage()
    @State private var preview: HistoryPreview?
    @State private var note = ""
    @State private var working = false
    @State private var agent = ProviderID.claude
    @State private var label = ""
    @State private var root = ""
    @State private var legacy = 0
    @State private var scheduled = [ScheduledPrompt]()
    @State private var runAt = Date().addingTimeInterval(3600)
    @State private var prompt = ""
    @State private var project = ""
    @State private var confirmAssignment = false
    @State private var profileDraft: AgentProfile?
    @State private var categoryToDelete: HistoryCategory?

    private var profile: AgentProfile? { profiles.first { $0.id == scope } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Data Collection", systemImage: "externaldrive").font(.title2.bold())
                Spacer()
                Picker("Settings for", selection: $scope) {
                    Text("All profiles").tag("*")
                    ForEach(profiles) { Text($0.title).tag($0.id) }
                }.fixedSize()
            }.padding()
            Divider()
            Form {
                if let p = profile {
                    connection(p)
                    if p.account != nil { scheduling(p) }
                } else {
                    addProfile
                }
                policySection
                if let p = profile { sources(p) }
                categories
                storage
            }.formStyle(.grouped)
            Divider()
            HStack {
                if working { ProgressView().controlSize(.small) }
                Text(note).font(.callout).textSelection(.enabled).lineLimit(3)
                Spacer()
                if profile != nil {
                    Button("Use global settings") {
                        run {
                            try await store.setPolicy(nil, scope: scope)
                            try await reload()
                        }
                    }
                }
                Button("Save settings") {
                    run {
                        try await store.setPolicy(policy, scope: scope)
                        try await reload()
                        note = "Settings saved"
                    }
                }.buttonStyle(.borderedProminent)
            }.padding()
        }
        .disabled(working)
        .task(id: scope) {
            do { try await reload() } catch { note = error.localizedDescription }
        }
        .confirmationDialog(
            "Assign all pending \(profile?.agent.displayName ?? "") schedules without an account to this profile?",
            isPresented: $confirmAssignment
        ) {
            if let p = profile {
                Button("Assign to \(p.label)") {
                    run {
                        try await store.assignLegacy(p)
                        try await reload()
                    }
                }
            }
        }
        .alert(
            "Delete archived records?",
            isPresented: Binding(
                get: { categoryToDelete != nil },
                set: { if !$0 { categoryToDelete = nil } }), presenting: categoryToDelete
        ) { category in
            Button("Delete permanently", role: .destructive) {
                run {
                    var filter = HistoryFilter()
                    filter.profile = scope == "*" ? "" : scope
                    filter.category = category.rawValue
                    try await store.delete(filter)
                    try await reload()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { category in
            Text(
                "Remove \(category.rawValue.lowercased()) from the selected archive scope. The original CLI files remain."
            )
        }
    }

    private var addProfile: some View {
        Section("Accounts") {
            ForEach(profiles) { p in
                Button {
                    scope = p.id
                } label: {
                    HStack {
                        Label(p.title, systemImage: p.icon).foregroundStyle(p.tint)
                        Spacer()
                        Text(p.account == nil ? "Verify login" : (p.monitored ? "Verified" : "Paused"))
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                    }
                }.buttonStyle(.plain)
            }
            DisclosureGroup("Connect another account") {
                Picker("Agent", selection: $agent) { ForEach(ProviderID.allCases) { Text($0.displayName).tag($0) } }
                TextField("Profile name", text: $label)
                HStack {
                    TextField("Configuration directory", text: $root)
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.canCreateDirectories = true
                        if panel.runModal() == .OK { root = panel.url?.path ?? "" }
                    }
                }
                Text("Choose an existing \(agent.homeVariable) folder or create an empty one for a separate login.")
                    .foregroundStyle(.secondary)
                Button("Connect profile") {
                    run {
                        let p = AgentProfile(agent: agent, root: root, label: label)
                        try await store.save(p)
                        root = ""
                        label = ""
                        scope = p.id
                    }
                }.disabled(label.isEmpty || !root.hasPrefix("/"))
            }
        }
    }

    private func connection(_ p: AgentProfile) -> some View {
        Section("Account") {
            LabeledContent(p.agent.homeVariable, value: p.root).textSelection(.enabled)
            if p.account == nil && legacy > 0 {
                Text("\(legacy) pending schedules need an account. Verify this login to review them.").foregroundStyle(
                    .orange)
            }
            if let key = p.identity { LabeledContent("Verified identity", value: String(key.prefix(12))) }
            if let draft = Binding($profileDraft) {
                TextField("Name", text: draft.label)
                Picker("Color", selection: draft.color) {
                    ForEach(["blue", "orange", "green", "purple", "pink"], id: \.self) { Text($0.capitalized).tag($0) }
                }
                Picker("Icon", selection: draft.icon) {
                    ForEach(["person.crop.circle", "briefcase", "house", "laptopcomputer"], id: \.self) {
                        Image(systemName: $0).tag($0)
                    }
                }
                Toggle("Monitor this profile", isOn: draft.monitored)
                Button("Update profile") {
                    run {
                        try await store.save(draft.wrappedValue)
                        try await reload()
                    }
                }
            }
            HStack {
                Button("Verify login") {
                    run {
                        _ = try await store.verify(p)
                        try await reload()
                        note = "Verified"
                    }
                }
                if p.account == nil && p.id != p.agent.rawValue {
                    Button("Sign in with \(p.agent.displayName)") {
                        run {
                            let cli = try await store.cli(p.agent)
                            let login = try DisclaimingSpawn.launch(
                                executableURL: cli,
                                arguments: p.agent == .claude ? ["auth", "login"] : ["login"],
                                environment: p.environment, stdout: .devNull, stderr: .devNull)
                            guard await login.wait() == 0 else { throw ArchiveError.identity }
                            _ = try await store.verify(p)
                            try await reload()
                        }
                    }
                }
                if legacy > 0 && p.identity != nil {
                    Button("Assign \(legacy) pending schedules…") { confirmAssignment = true }
                }
            }
            Text(
                "Verification pins this profile to its current login. Historical sessions stay unassigned until you assign them in History."
            )
            .foregroundStyle(.secondary)
        }
    }

    private func scheduling(_ p: AgentProfile) -> some View {
        Section("Scheduling · " + p.title) {
            DisclosureGroup("Schedule a prompt") {
                DatePicker("Run at", selection: $runAt, in: Date()...)
                TextField("Project directory (optional)", text: $project)
                TextEditor(text: $prompt).frame(height: 75)
                Text(
                    "Scheduled instructions are stored in the local scheduling database. They will be sent to this agent at the selected time."
                )
                .foregroundStyle(.secondary)
                Button("Schedule with " + p.label) {
                    run {
                        try await store.schedule(p, at: runAt, prompt: prompt, project: project.isEmpty ? nil : project)
                        prompt = ""
                        try await reload()
                        note = "Prompt scheduled"
                    }
                }.disabled(prompt.isEmpty || (!project.isEmpty && !project.hasPrefix("/")))
            }
            ForEach(scheduled) { item in
                LabeledContent(item.runAt.formatted(), value: item.lastError ?? item.status.rawValue.capitalized)
            }
        }
    }

    private var policySection: some View {
        Section("Local history") {
            Toggle("Enable data collection", isOn: $policy.enabled)
            Text(
                "Collection can retain private code, prompts, tool output and attachments on this Mac after the original files disappear. Content is encrypted with a Keychain key. Project paths, dates and counts remain in the local database."
            )
            .foregroundStyle(.secondary)
            Toggle("Import existing history", isOn: $policy.scan)
            Toggle("Monitor new activity", isOn: $policy.live)
            Toggle("Keep history after source deletion", isOn: $policy.preserve)
            Text(
                "Global restrictions apply to all profiles. Once saved, pausing collection also pauses quota monitoring. Existing records and scheduled commands remain in place."
            )
            .foregroundStyle(.secondary)
        }
    }

    private func sources(_ p: AgentProfile) -> some View {
        Section("Data sources") {
            let on = p.monitored && policy.enabled
            LabeledContent("Archive scan · no quota used", value: on && policy.scan ? "Enabled" : "Off")
            Text(
                p.agent == .claude
                    ? "projects/ · history.jsonl · tasks/ · file-history/ · tool-results/"
                    : "sessions/ · archived_sessions/ · history.jsonl · recorded token and quota events"
            )
            .font(.callout.monospaced()).textSelection(.enabled)
            LabeledContent("Live transcript monitoring", value: on && policy.live ? "Enabled" : "Off")
            Text(
                p.agent == .claude
                    ? "Quota checks can consume usage. C5h uses its existing activity and window checks. Expired transcripts cannot be recovered."
                    : "Account summaries require a supported Codex login. They are separate from local session totals.")
            if p.agent == .claude {
                Toggle(
                    "Receive OpenTelemetry on this Mac",
                    isOn: Binding(
                        get: { policy.telemetryID != nil },
                        set: { policy.telemetryID = $0 ? UUID() : nil }
                    )
                ).disabled(!policy.exclusions.isEmpty)
                if let path = policy.telemetryID {
                    Text(
                        "Requires the background helper and no excluded projects. Configure Claude Code with OTLP over HTTP/JSON. Telemetry observations are kept separate from transcript totals."
                    )
                    Text("http://127.0.0.1:14318/" + path.uuidString).font(.callout.monospaced()).textSelection(
                        .enabled)
                }
                Toggle("Accept local Claude hook and status line input", isOn: $policy.passiveClaude)
                if policy.passiveClaude {
                    let path = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/C5hHelper").path
                    Text(
                        "Save settings, then add this command to a Claude Code hook or pipe status line JSON to it. C5h leaves your CLI settings unchanged."
                    )
                    Text("'" + path.replacingOccurrences(of: "'", with: "'\\''") + "' --capture-claude " + p.id)
                        .font(.callout.monospaced()).textSelection(.enabled)
                }
            }
            HStack {
                Button("Preview files") { run { preview = try await store.preview(p) } }
                Button("Scan now") {
                    run {
                        try await store.scan(p, full: true)
                        try await reload()
                    }
                }
                .disabled(!on || !policy.scan)
                Button("Refresh live data") {
                    run {
                        try await store.refresh(p, manual: true)
                        try await reload()
                    }
                }
                .disabled(!on || !policy.live || p.identity == nil)
            }
            if p.agent == .codex {
                Button("Check active and archived Codex threads…") {
                    run {
                        let count = try await store.backfillThreads(p)
                        try await reload()
                        note = "Checked \(count) additional threads"
                    }
                }.disabled(!on || !policy.scan)
                Text(
                    "Reads stored threads through the local app server without resuming them. Uses session files first."
                )
                .foregroundStyle(.secondary)
            }
            if let preview {
                Text("\(preview.files) files · \(preview.bytes.formatted(.byteCount(style: .file))) before compression")
            }
            LabeledContent("Last archive scan", value: coverage.scanned?.formatted() ?? "No scan yet")
            LabeledContent("Last live check", value: coverage.refreshed?.formatted() ?? "No check yet")
            if let first = coverage.first, let last = coverage.last {
                LabeledContent("Coverage", value: first.formatted() + " to " + last.formatted())
            }
            Text(
                "\(coverage.files) files · \(coverage.sessions) sessions · \(coverage.unassigned) unassigned · \(coverage.skipped) skipped"
            )
            if let warning = coverage.warning ?? coverage.pollError { Text(warning).foregroundStyle(.orange) }
        }
    }

    private var categories: some View {
        Section("Archive categories") {
            ForEach(HistoryCategory.allCases, id: \.self) { category in
                HStack {
                    Toggle(
                        category.rawValue,
                        isOn: Binding(
                            get: { policy.categories.contains(category) },
                            set: { on in
                                if on { policy.categories.insert(category) } else { policy.categories.remove(category) }
                            }))
                    if let size = coverage.bytes[category.rawValue] {
                        Text(size.formatted(.byteCount(style: .file))).font(.caption).foregroundStyle(.secondary)
                    }
                    if !policy.categories.contains(category) {
                        Button("Delete existing…", role: .destructive) { categoryToDelete = category }
                    }
                }
            }
        }
    }

    private var storage: some View {
        Section("Storage") {
            LabeledContent("Archive encryption", value: "AES-GCM · Keychain")
            TextField("Retention in days (0 keeps forever)", value: $policy.days, format: .number)
            TextField("Storage limit in MB (0 is unlimited)", value: $policy.limitMB, format: .number)
            Text("Excluded projects or directories, one absolute path per line")
            TextEditor(
                text: Binding(
                    get: { policy.exclusions.joined(separator: "\n") },
                    set: { policy.exclusions = $0.components(separatedBy: "\n") })
            )
            .frame(minHeight: 55).font(.body.monospaced())
        }
    }

    private func reload() async throws {
        profiles = try await store.profiles()
        profileDraft = profile
        policy = try await store.policy(scope)
        preview = nil
        if let p = profile {
            coverage = try await store.coverage(p.id)
            legacy = try await store.pending(p.agent)
            scheduled = try await store.scheduleStatus(p)
        } else {
            coverage = Coverage()
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        working = true
        note = ""
        Task {
            defer { working = false }
            do { try await action() } catch { note = error.localizedDescription }
        }
    }
}

extension AgentProfile {
    var title: String { agent.displayName + " · " + label }
    var tint: Color {
        switch color {
        case "green": .green
        case "purple": .purple
        case "orange": .orange
        case "pink": .pink
        default: .blue
        }
    }
}
