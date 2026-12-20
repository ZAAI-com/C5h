import C5hCore
import C5hStore
import Charts
import SwiftUI

struct AnalyticsView: View {
    let store: HistoryStore
    @State private var profiles = [AgentProfile]()
    @State private var filter = HistoryFilter()
    @State private var group = MetricGroup.model
    @State private var total: MetricRow?
    @State private var rows = [MetricRow]()
    @State private var activity = [MetricRow]()
    @State private var message = ""
    @State private var charges = [Charge]()
    @State private var charge = Charge()
    @State private var price = Price()
    @State private var estimates = [String: Double]()
    @State private var revision = 0
    @State private var section = "Usage"

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Label("Analytics", systemImage: "chart.bar.xaxis").font(.title2.bold())
                Spacer()
                Picker("Report", selection: $section) {
                    ForEach(["Usage", "Limits", "Spending"], id: \.self) { Text($0) }
                }.pickerStyle(.segmented).labelsHidden().frame(width: 310)
            }
            if section != "Limits" { HistoryFilters(filter: $filter, profiles: profiles) }
            if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch section {
                    case "Limits":
                        ForEach(profiles) { QuotaCard(store: store, profile: $0) }
                    case "Spending": spending
                    default: usage
                    }
                }.padding(.horizontal, 2).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding()
        .task {
            profiles = (try? await store.profiles()) ?? []
            charge.account = profiles.compactMap(\.account).first ?? ""
        }
        .task(id: Request(filter: filter, group: group, revision: revision)) {
            do {
                try await Task.sleep(for: .milliseconds(200))
                let totals = try await store.metrics(filter, group: .overview).first
                let result = try await store.metrics(filter, group: group)
                let days = try await store.metrics(filter, group: .activity)
                let costs = try await store.estimates(filter)
                let bills = try await store.charges(account: filter.owner)
                try Task.checkCancellation()
                total = totals
                rows = result
                activity = days
                estimates = costs
                charges = bills
                message = ""
            } catch { if !Task.isCancelled { message = error.localizedDescription } }
        }
    }

    private struct Request: Hashable {
        let filter: HistoryFilter
        let group: MetricGroup
        let revision: Int
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).foregroundStyle(.secondary).font(.callout)
            Text(value).font(.title2.bold().monospacedDigit()).lineLimit(1).minimumScaleFactor(0.65)
        }.frame(maxWidth: .infinity, alignment: .leading)
            .padding().background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
    }

    @ViewBuilder private var usage: some View {
        HStack {
            metric("Local tokens", total?.tokens?.formatted() ?? "Unknown")
            metric("Sessions", (total?.sessions ?? 0).formatted())
            metric("Active days", (total?.days ?? 0).formatted())
            metric("Errors", (total?.errors ?? 0).formatted())
        }
        if let total {
            HStack {
                metric("Input", total.input?.formatted() ?? "Unknown")
                metric("Output", total.output?.formatted() ?? "Unknown")
                metric("Cache reads", total.cached?.formatted() ?? "Unknown")
                metric("Reasoning", total.reasoning?.formatted() ?? "Unknown")
            }
            Text("Token categories can overlap. Provider totals are shown separately in Limits.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Daily activity").font(.headline)
            Chart(Array(activity.prefix(60).reversed())) { day in
                BarMark(x: .value("Day", day.id), y: .value("Events", day.events)).cornerRadius(3)
            }.chartXAxis(.hidden).frame(height: 110)
            Heatmap(activity: activity)
            Picker("Breakdown", selection: $group) {
                ForEach(MetricGroup.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.fixedSize()
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(rows) { row in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(row.id).font(.headline).textSelection(.enabled)
                            Text("\(row.sessions) sessions · \(row.events) events · \(row.errors) errors")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let duration = row.duration { Text("\(duration, specifier: "%.2f")s avg") }
                        if let context = row.context { Text("\(context.formatted()) context") }
                        if let tokens = row.tokens { Text(tokens.formatted() + " tokens").monospacedDigit() }
                    }
                    Divider()
                }
            }
        } else {
            ContentUnavailableView(
                "No local events", systemImage: "chart.bar",
                description: Text("Scan history in Data Collection or change the filters."))
        }
    }

    private var spending: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Recorded expenses").font(.title3.bold())
            Text(
                "Billing uses the account and date filters through today. Usage estimates also use the project, profile and event filters."
            )
            .foregroundStyle(.secondary)
            ForEach(Array(Set(charges.map(\.currency))).sorted(), id: \.self) { unit in
                let amount = charges.filter { $0.currency == unit }.reduce(0.0) {
                    $0
                        + $1.expense(
                            in: DateInterval(start: filter.start, end: max(filter.start, min(filter.end, .now))))
                }
                HStack {
                    metric("Expenses", amount.formatted(.currency(code: unit)))
                    if let total {
                        metric("Per session", (amount / Double(total.sessions)).formatted(.currency(code: unit)))
                        metric("Per active day", (amount / Double(total.days)).formatted(.currency(code: unit)))
                    }
                }
            }
            ForEach(charges) { entry in
                HStack {
                    Text(profiles.first { $0.account == entry.account }?.title ?? "Account")
                    Text(entry.kind.rawValue)
                    Text(entry.start, style: .date)
                    Spacer()
                    Text(entry.amount.formatted(.currency(code: entry.currency)))
                    Button("Remove") { change { try await store.removeCharge(entry.id) } }
                }
            }
            GroupBox("Record a charge") {
                VStack {
                    HStack {
                        Picker("Account", selection: $charge.account) {
                            Text("Choose verified login").tag("")
                            ForEach(profiles) { p in if let id = p.account { Text(p.title).tag(id) } }
                        }
                        Picker("Type", selection: $charge.kind) {
                            ForEach(ChargeType.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                    }
                    HStack {
                        TextField("Amount", value: $charge.amount, format: .number)
                        TextField("Currency", text: $charge.currency).frame(width: 60)
                        DatePicker("Start", selection: $charge.start, displayedComponents: .date)
                        Toggle(
                            "Ends",
                            isOn: Binding(
                                get: { charge.end != nil },
                                set: {
                                    charge.end = $0 ? charge.start.addingTimeInterval(86400) : nil
                                }))
                        if let end = Binding($charge.end) {
                            DatePicker("End", selection: end, displayedComponents: .date).labelsHidden()
                        }
                        Button("Add") {
                            change {
                                try await store.save(charge)
                                charge.id = UUID().uuidString
                            }
                        }
                        .disabled(charge.account.isEmpty)
                    }
                }.padding(8)
            }
            Text("API-equivalent estimates").font(.title3.bold())
            Text("Only events with matching model prices are included. These estimates are separate from bills.")
                .foregroundStyle(.secondary)
            ForEach(estimates.keys.sorted(), id: \.self) { unit in
                metric("Estimated usage", (estimates[unit] ?? 0).formatted(.currency(code: unit)))
            }
            if let reported = total?.cost {
                metric("Session-reported cost", reported.formatted(.currency(code: "USD")))
            }
            GroupBox("Price per million tokens") {
                VStack {
                    HStack {
                        TextField("Exact model ID", text: $price.model)
                        TextField("Currency", text: $price.currency).frame(width: 60)
                        DatePicker("Effective", selection: $price.start, displayedComponents: .date)
                    }
                    HStack {
                        Text("Input")
                        TextField("Input", value: $price.input, format: .number)
                        Text("Output")
                        TextField("Output", value: $price.output, format: .number)
                        Text("Cache read")
                        TextField("Read", value: $price.cacheRead, format: .number)
                        Text("Write")
                        TextField("Write", value: $price.cacheWrite, format: .number)
                        Button("Save rate") {
                            change {
                                price.start = Calendar.current.startOfDay(for: price.start)
                                try await store.save(price)
                            }
                        }
                    }
                }.padding(8)
            }
        }.textFieldStyle(.roundedBorder)
    }

    private func change(_ work: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await work()
                revision += 1
            } catch { message = error.localizedDescription }
        }
    }
}

private struct Heatmap: View {
    let activity: [MetricRow]
    var body: some View {
        let values = Dictionary(uniqueKeysWithValues: activity.map { ($0.id, $0.events) })
        let maximum = max(1, values.values.max() ?? 1)
        VStack(alignment: .leading) {
            Text("Past 52 weeks").font(.headline)
            LazyHGrid(rows: Array(repeating: GridItem(.fixed(9), spacing: 2), count: 7), spacing: 2) {
                ForEach(0..<364, id: \.self) { i in
                    let date = Calendar.current.date(byAdding: .day, value: i - 363, to: .now) ?? .now
                    let day = DateTimeService.localDate(for: date, in: .current)
                    let count = values[day] ?? 0
                    RoundedRectangle(cornerRadius: 2)
                        .fill(
                            count == 0
                                ? Color.secondary.opacity(0.12)
                                : Color.accentColor.opacity(0.2 + 0.8 * sqrt(Double(count) / Double(maximum)))
                        )
                        .frame(width: 9, height: 9).help("\(day) · \(count) events")
                }
            }.frame(height: 78)
        }
    }
}

private struct QuotaCard: View {
    let store: HistoryStore
    let profile: AgentProfile
    @State private var series = [UsagePoint]()
    @State private var report: QuotaReport?
    @State private var plans = [String]()
    @State private var summary: AccountSummary?
    @State private var error = ""

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                Label(profile.title, systemImage: profile.icon).font(.headline).foregroundStyle(profile.tint)
                if let point = series.last {
                    Text("Last observed \(point.capturedAt.formatted())").foregroundStyle(.secondary)
                    if let f = point.fiveHour {
                        ProgressView("5 hour · \(f, specifier: "%.1f")%", value: f, total: 100)
                    }
                    if let w = point.sevenDay {
                        ProgressView("Weekly · \(w, specifier: "%.1f")%", value: w, total: 100)
                    }
                    if let report {
                        Text("\(report.hits) observed limit hits across \(report.windows) windows in 90 days")
                        if let pct = report.unused {
                            Text(
                                "Average unused capacity · \(pct, specifier: "%.1f")% (last reading within 15 min of reset)"
                            )
                        }
                        if let time = report.projection {
                            Text("Estimated limit at current pace · " + time.formatted())
                        }
                        ForEach(report.buckets) { item in LabeledContent(item.id, value: item.detail) }
                    }
                    if let end = point.fiveHourResetsAt { Text("Reset \(end.formatted())") }
                } else {
                    Text("No live readings for this profile yet.").foregroundStyle(.secondary)
                }
                if !plans.isEmpty {
                    DisclosureGroup("Observed plans") {
                        ForEach(plans.indices, id: \.self) { i in Text(plans[i]) }
                    }
                }
                if let metrics = summary?.summary {
                    Text("Provider-reported usage").font(.headline)
                    if let count = metrics.lifetimeTokens { Text("Lifetime tokens · \(count.formatted())") }
                    if let count = metrics.peakDailyTokens { Text("Peak day · \(count.formatted()) tokens") }
                    if let streak = metrics.currentStreakDays { Text("Current streak · \(streak) days") }
                    if let longest = metrics.longestStreakDays { Text("Longest streak · \(longest) days") }
                    if let turn = metrics.longestRunningTurnSec { Text("Longest turn · \(turn) seconds") }
                }
                if let buckets = summary?.dailyUsageBuckets, !buckets.isEmpty {
                    Chart(buckets, id: \.startDate) { d in
                        BarMark(x: .value("Day", d.startDate), y: .value("Tokens", d.tokens))
                    }.chartXAxis(.hidden).frame(height: 100)
                }
                if !error.isEmpty { Text(error) }
            }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
        }.task {
            do {
                let db = try await store.usageDatabase(profile)
                let snapshots = try await GRDBUsageSnapshotRepository(database: db).fetchInRange(
                    providerID: profile.agent,
                    interval: DateInterval(start: Date().addingTimeInterval(-90 * 86400), end: .now))
                series =
                    UsageHistorySeries(
                        providerID: profile.agent,
                        snapshots: snapshots.filter { $0.accountKey == profile.identity }
                    ).points
                report = QuotaReport(points: series, latest: snapshots.last { $0.accountKey == profile.identity })
                if let account = profile.account {
                    plans = try await store.plans(account)
                    summary = try await store.summary(account)
                }
            } catch { self.error = error.localizedDescription }
        }
    }
}
