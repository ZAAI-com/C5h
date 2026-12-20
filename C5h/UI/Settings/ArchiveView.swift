import C5hCore
import C5hStore
import SwiftUI

struct HistoryFilters: View {
    @Binding var filter: HistoryFilter
    let profiles: [AgentProfile]
    @State private var dateRange = false
    @State private var from = Calendar.current.date(byAdding: .month, value: -1, to: .now) ?? .now
    @State private var through = Date()
    var body: some View {
        VStack {
            HStack {
                Picker("Profile", selection: $filter.profile) {
                    Text("All profiles").tag("")
                    ForEach(profiles) { Text($0.title).tag($0.id) }
                }
                Picker("Account", selection: $filter.owner) {
                    Text("All accounts").tag("")
                    Text("Unassigned").tag("unassigned")
                    ForEach(profiles) { p in
                        if let account = p.account { Text(p.title).tag(account) }
                    }
                }
                Toggle("Dates", isOn: $dateRange).toggleStyle(.button)
                Button("Clear") {
                    dateRange = false
                    filter = HistoryFilter()
                }
            }
            if dateRange {
                HStack {
                    DatePicker("From", selection: $from, in: ...through, displayedComponents: .date)
                    DatePicker("Through", selection: $through, in: from..., displayedComponents: .date)
                }
            }
            HStack {
                TextField("Project contains", text: $filter.project)
                TextField("Model ID", text: $filter.model)
                TextField("Tool name", text: $filter.tool)
                Picker("Category", selection: $filter.category) {
                    Text("All categories").tag("")
                    ForEach(HistoryCategory.allCases, id: \.self) { Text($0.rawValue).tag($0.rawValue) }
                }.labelsHidden().frame(maxWidth: 180)
            }.textFieldStyle(.roundedBorder)
        }.onChange(of: [from, through, dateRange ? Date.distantFuture : Date.distantPast]) {
            filter.start = dateRange ? Calendar.current.startOfDay(for: from) : .distantPast
            filter.end = dateRange ? Calendar.current.dateInterval(of: .day, for: through)!.end : .distantFuture
        }
    }
}

struct ArchiveView: View {
    let store: HistoryStore
    @State private var filter = HistoryFilter()
    @State private var profiles = [AgentProfile]()
    @State private var search = ""
    @State private var sessions = [HistorySession]()
    @State private var selected: String?
    @State private var items = [HistoryItem]()
    @State private var notice = ""
    @State private var loading = false
    @State private var confirmation = false
    @State private var assignment: AgentProfile?
    @State private var transferKey = ""
    @State private var original: URL?
    @State private var page = 0
    @State private var itemPage = 0
    @State private var revision = 0
    @State private var sessionEstimate = [String: Double]()
    private var current: HistorySession? { sessions.first { $0.id == selected } }

    private var selection: HistoryFilter {
        var selection = filter
        selection.session = selected ?? ""
        return selection
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Label("History", systemImage: "clock.arrow.circlepath").font(.title2.bold())
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                TextField("Search encrypted content", text: $search)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 250)
                actions.disabled(loading || sessions.isEmpty || (!search.isEmpty && selected == nil))
            }
            HistoryFilters(filter: $filter, profiles: profiles)
            if !notice.isEmpty { Text(notice).foregroundStyle(.secondary).textSelection(.enabled) }
            Divider()
            HSplitView {
                browser.frame(minWidth: 220, idealWidth: 275, maxWidth: 365)
                reader.frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding()
        .task { profiles = (try? await store.profiles()) ?? [] }
        .onChange(of: filter) { page = 0 }
        .onChange(of: search) { page = 0 }
        .task(id: Query(filter: filter, text: search, page: page, revision: revision)) {
            loading = true
            selected = nil
            notice = ""
            do {
                try await Task.sleep(for: .milliseconds(260))
                let result = try await store.sessions(filter, search: search, limit: 75, offset: page * 75)
                try Task.checkCancellation()
                sessions = result
            } catch { if !Task.isCancelled { notice = error.localizedDescription } }
            if !Task.isCancelled { loading = false }
        }
        .onChange(of: selected) { itemPage = 0 }
        .task(id: "\(selected ?? "")-\(itemPage)") {
            items = []
            original = nil
            guard let selected else { return }
            do {
                var query = HistoryFilter()
                query.session = selected
                let result = try await store.items(query, offset: itemPage * 100)
                let file = try await store.original(selected)
                let estimate = try await store.estimates(query)
                try Task.checkCancellation()
                original = file
                items = result
                sessionEstimate = estimate
            } catch { if !Task.isCancelled { notice = error.localizedDescription } }
        }
        .alert(
            "Permanently delete \(selected == nil ? "all matching archived events" : "matching events in this session")?",
            isPresented: $confirmation
        ) {
            Button("Delete", role: .destructive) { change { try await store.delete(selection) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The original CLI files remain. Deleted events will be excluded from future scans.")
        }
        .alert(
            "Assign \(selected == nil ? "all matching sessions" : "this session")?",
            isPresented: Binding(
                get: { assignment != nil }, set: { if !$0 { assignment = nil } }), presenting: assignment
        ) { target in
            Button("Assign to \(target.title)") { change { try await store.assign(selection, to: target) } }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            Text("Applies to entire \(target.agent.displayName) sessions, including events outside the date filter.")
        }
        .sheet(isPresented: Binding(get: { !transferKey.isEmpty }, set: { if !$0 { transferKey = "" } })) {
            VStack(spacing: 16) {
                Text("Save your archive key").font(.title2)
                Text("Keep this key separate from the encrypted export. C5h cannot recover it.")
                Text(transferKey).font(.body.monospaced()).textSelection(.enabled)
                Button("Done") { transferKey = "" }
            }.padding(32)
        }
    }

    private struct Query: Hashable {
        let filter: HistoryFilter
        let text: String
        let page, revision: Int
    }

    private var actions: some View {
        Menu(selected == nil ? "All matching events" : "Selected session") {
            Menu("Export") {
                ForEach(HistoryStore.ExportFormat.allCases, id: \.self) { format in
                    Button(format == .encrypted ? "Encrypted archive…" : "Plaintext \(format.rawValue.uppercased())…") {
                        export(format)
                    }
                }
            }
            Menu("Assign sessions") {
                ForEach(profiles.filter { $0.account != nil }) { p in Button(p.title) { assignment = p } }
            }
            Button("Delete…", role: .destructive) { confirmation = true }
        }.fixedSize()
    }

    private var browser: some View {
        VStack {
            List(sessions, selection: $selected) { session in
                VStack(alignment: .leading, spacing: 5) {
                    Text(
                        session.project.map { URL(fileURLWithPath: $0).lastPathComponent } ?? session.agent.capitalized
                    )
                    .font(.headline).lineLimit(1)
                    Text(
                        (profiles.first { $0.id == session.profile }?.title ?? session.agent) + " · "
                            + session.attribution
                    )
                    .font(.caption).foregroundStyle(.secondary)
                    Text(session.ended.formatted() + (session.tokens.map { " · " + $0.formatted() + " tokens" } ?? ""))
                        .font(.caption2)
                }.padding(.vertical, 4).tag(session.id)
            }.listStyle(.plain)
            HStack {
                Button("Previous") { page -= 1 }.disabled(page == 0)
                Text("\(page + 1)")
                Button("Next") { page += 1 }.disabled(sessions.count < 75)
                Button("Deselect") { selected = nil }.disabled(selected == nil)
            }.controlSize(.small)
        }
    }

    @ViewBuilder private var reader: some View {
        if let current {
            VStack(alignment: .leading) {
                HStack {
                    Text(current.project ?? current.agent).font(.headline).textSelection(.enabled)
                    Spacer()
                    if let original {
                        Button("Reveal source") { NSWorkspace.shared.activateFileViewerSelecting([original]) }
                    }
                }
                Text(
                    "\(current.started.formatted()) to \(current.ended.formatted()) · \(current.count) matching events"
                )
                .font(.caption).foregroundStyle(.secondary)
                ForEach(sessionEstimate.keys.sorted(), id: \.self) { unit in
                    Text("Estimated API cost · " + (sessionEstimate[unit] ?? 0).formatted(.currency(code: unit)))
                }
                if let parent = current.parent { Button("Parent session") { navigate(parent) } }
                ForEach(sessions.filter { $0.parent == current.id }) { child in
                    Button("Subagent · \(child.started.formatted())") { navigate(child.id) }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(items) { event in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(event.tool ?? event.category).font(.headline)
                                    Spacer()
                                    Text(event.time.formatted()).font(.caption)
                                }
                                Text(
                                    [event.model, event.status, event.total.map { "\($0.formatted()) tokens" }]
                                        .compactMap { $0 }.joined(separator: " · ")
                                ).font(.caption).foregroundStyle(.secondary)
                                if let text = event.text {
                                    if event.category == HistoryCategory.metadata.rawValue || text.count > 4000 {
                                        DisclosureGroup("Show details") {
                                            Text(verbatim: text).textSelection(.enabled).font(.body)
                                        }
                                    } else {
                                        Text(verbatim: text).textSelection(.enabled).font(.body)
                                    }
                                } else if let bytes = event.base64 {
                                    Button("Save attachment…") {
                                        let panel = NSSavePanel()
                                        if panel.runModal() == .OK, let url = panel.url {
                                            do {
                                                try Data(base64Encoded: bytes)?.write(to: url, options: .atomic)
                                            } catch { notice = error.localizedDescription }
                                        }
                                    }
                                }
                            }.padding(12).background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
                        }
                    }
                }.id("\(current.id)-\(itemPage)")
                HStack {
                    Button("Earlier") { itemPage -= 1 }.disabled(itemPage == 0)
                    Button("Later") { itemPage += 1 }.disabled(items.count < 100)
                }
            }.padding(.leading)
        } else {
            ContentUnavailableView(
                sessions.isEmpty ? "No matching history" : "Choose a session",
                systemImage: "text.bubble",
                description: Text(
                    sessions.isEmpty
                        ? "Enable Data Collection and scan an available profile, or change filters."
                        : "Open a conversation to see its messages, tools and usage."))
        }
    }

    private func navigate(_ id: String) {
        Task {
            var query = HistoryFilter()
            query.session = id
            if let target = try? await store.sessions(query).first {
                if !sessions.contains(target) { sessions.append(target) }
                selected = id
            } else {
                notice = "Related session unavailable."
            }
        }
    }

    private func change(_ work: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await work()
                revision += 1
            } catch { notice = error.localizedDescription }
        }
    }

    private func export(_ format: HistoryStore.ExportFormat) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "C5h-history." + (format == .encrypted ? "c5h" : format.rawValue)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let query = selection
        Task {
            do {
                transferKey = try await store.export(query, to: url, format: format) ?? ""
                notice = "Export saved"
            } catch { notice = error.localizedDescription }
        }
    }
}
