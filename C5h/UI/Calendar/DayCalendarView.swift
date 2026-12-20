import SwiftUI
import C5hStore
import C5hCore

struct DayCalendarView: View {
    @Environment(AppEnvironment.self) private var appEnv
    @State private var profiles = [AgentProfile]()
    let viewModel: DayCalendarViewModel
    let layout: CalendarLayoutConfig
    let now: Date
    var showWeekly: Bool = true
    let onSelectPlanned: (PlannedWindow) -> Void
    let onSelectActual: (ActualWindow5h) -> Void
    let onSelectWeekly: (ActualWindow7d) -> Void
    let onMovePlanned: (PlannedWindow, Date) -> Void

    private static let minPixelsPerMinute: CGFloat = 0.3
    private static let gridVerticalPadding: CGFloat = 16
    private static let headerTopInset: CGFloat = 4
    private static let headerGap: CGFloat = 6

    /// Measured height of the floating provider headers. 00:00 sits below
    /// them, so a block that starts at midnight (or the day before) doesn't
    /// put its first text row under a header.
    @State private var headerHeight: CGFloat = 22

    private var gridTopPadding: CGFloat {
        max(Self.gridVerticalPadding, Self.headerTopInset + headerHeight + Self.headerGap)
    }

    var body: some View {
        GeometryReader { proxy in
            let providers = ProviderID.allCases
            let usableHeight = max(
                0,
                proxy.size.height - proxy.safeAreaInsets.top
            )
            let availableForGrid = max(0, usableHeight - gridTopPadding - Self.gridVerticalPadding)
            let fitPpm = availableForGrid / (24 * 60)
            let dynamicLayout: CalendarLayoutConfig = {
                var l = layout
                l.pixelsPerMinute = max(Self.minPixelsPerMinute, fitPpm)
                return l
            }()
            let columnWidth = max(
                dynamicLayout.providerMinWidth,
                (proxy.size.width - 2 * dynamicLayout.timeRulerWidth) / CGFloat(providers.count)
            )
            let overflowsViewport = dynamicLayout.dayHeight + gridTopPadding + Self.gridVerticalPadding > usableHeight
            ZStack(alignment: .topLeading) {
                ScrollViewReader { scroller in
                    ScrollView {
                        ZStack(alignment: .topLeading) {
                            HStack(alignment: .top, spacing: 0) {
                                TimeRulerView(
                                    layout: dynamicLayout,
                                    now: Calendar.current.isDate(viewModel.date, inSameDayAs: now) ? now : nil
                                )
                                .id("ruler")
                                ForEach(providers) { providerID in
                                    let cw = viewModel.windows(for: providerID)
                                    ProviderColumnView(
                                        providerID: providerID,
                                        plannedWindows: cw.planned,
                                        actualSegments: cw.actual,
                                        weeklySegments: showWeekly ? viewModel.weeklySegments(for: providerID) : [],
                                        weeklyYieldsToPlanning: !viewModel.weeklyOnlyProviders.contains(providerID),
                                        history: viewModel.history(for: providerID),
                                        resetWindowIDs: resetWindowIDs(for: cw.actual, providerID: providerID),
                                        date: viewModel.date,
                                        now: now,
                                        layout: dynamicLayout,
                                        columnWidth: columnWidth,
                                        onSelectPlanned: onSelectPlanned,
                                        onSelectActual: onSelectActual,
                                        onSelectWeekly: onSelectWeekly,
                                        onMovePlanned: onMovePlanned,
                                        onQuickPlan: { start in
                                            Task {
                                                guard let db = appEnv.database else { return }
                                                await viewModel.quickPlan(provider: providerID, startAt: start, store: HistoryStore(db))
                                            }
                                        }
                                    )
                                }
                                TimeRulerView(
                                    layout: dynamicLayout,
                                    labelAlignment: .leading,
                                    now: Calendar.current.isDate(viewModel.date, inSameDayAs: now) ? now : nil
                                )
                            }
                            // The current-time line is drawn per provider column
                            // (in ProviderColumnView) so it can sit below the window
                            // blocks and pass behind their text.
                        }
                        .padding(.top, gridTopPadding)
                        .padding(.bottom, Self.gridVerticalPadding)
                        .background(.background)
                    }
                    .onAppear {
                        // Only auto-scroll to "now" when the day actually overflows the viewport;
                        // when the whole day fits, start at midnight.
                        guard overflowsViewport, dynamicLayout.dayHeight > 0 else { return }
                        let topInset = proxy.safeAreaInsets.top
                        let target = CalendarPositioning.yOffset(
                            for: now,
                            pixelsPerMinute: dynamicLayout.pixelsPerMinute
                        ) - 200 - topInset
                        scroller.scrollTo("ruler", anchor: UnitPoint(x: 0, y: max(0, target / dynamicLayout.dayHeight)))
                    }
                }

                HStack(spacing: 0) {
                    ForEach(providers) { providerID in
                        providerHeader(providerID: providerID)
                            .frame(width: columnWidth)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
                .padding(.leading, dynamicLayout.timeRulerWidth)
                .padding(.top, Self.headerTopInset)
            }
        }
        .ignoresSafeArea(.container, edges: .bottom)
        .background(.background, ignoresSafeAreaEdges: .all)
    }

    /// Actual windows that followed a detected quota reset, for the neutral
    /// reset glyph. Uses the same matching as the inspector so both stay in sync.
    private func resetWindowIDs(for segments: [ActualWindow5hDisplaySegment], providerID: ProviderID) -> Set<UUID> {
        Set(
            segments
                .filter { viewModel.fiveHourResetEvent(forWindowEndingAt: $0.window.endAt, providerID: providerID) != nil }
                .map(\.id)
        )
    }

    private func forEachProfile(_ provider: ProviderID) -> some View {
        ForEach(profiles.filter { $0.agent == provider }) { profile in
            Button(profile.label + (profile.identity == nil ? " (verify on scheduling)" : "")) {
                if let db = appEnv.database {
                    Task { await viewModel.select(profile, store: HistoryStore(db)) }
                }
            }
        }
    }

    private func providerHeader(providerID: ProviderID) -> some View {
        // LEVEL 1 day calendar, single allowed glass element on this screen,
        // floating identity label that hovers above the column content.
        HStack(spacing: 4) {
            Circle()
                .fill(C5hColors.tintForProvider(providerID))
                .frame(width: 6, height: 6)
            Menu {
                forEachProfile(providerID)
            } label: {
                Text(providerID.displayName + " · " + (viewModel.selectedProfiles[providerID]?.label ?? "Default"))
            }
            .fixedSize()
            .menuStyle(.borderlessButton)
            .font(C5hTypography.captionFont)
            .task {
                if let db = appEnv.database { profiles = (try? await HistoryStore(db).profiles()) ?? [] }
            }
        }
        .padding(.horizontal, C5hSpacing.sm)
        .padding(.vertical, 4)
        .glassEffect(C5hGlass.toolbar, in: .capsule)
    }
}
