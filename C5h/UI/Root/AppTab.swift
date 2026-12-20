import Foundation

enum AppTab: String, CaseIterable, Identifiable, Hashable, Sendable {
    case dashboard
    case today
    case tomorrow
    case calendar
    case history, analytics, collection
    case logs
    case providers
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dashboard: "Dashboard"
        case .today: "Today"
        case .tomorrow: "Tomorrow"
        case .calendar: "Week"
        case .history: "History"
        case .analytics: "Analytics"
        case .collection: "Data Collection"
        case .logs: "Logs"
        case .providers: "Providers"
        case .settings: "Settings"
        }
    }

    var systemImage: String {
        switch self {
        case .dashboard: "chart.xyaxis.line"
        case .today: "calendar.day.timeline.left"
        case .tomorrow: "calendar.badge.clock"
        case .calendar: "calendar"
        case .history: "clock.arrow.circlepath"
        case .analytics: "chart.bar.xaxis"
        case .collection: "externaldrive"
        case .logs: "terminal"
        case .providers: "shippingbox"
        case .settings: "gearshape"
        }
    }

    var navbarReloadHelp: String? {
        switch self {
        case .dashboard: "Reload dashboard"
        case .today: "Reload today"
        case .tomorrow: "Reload tomorrow"
        case .calendar: "Reload calendar"
        case .logs: "Reload logs"
        case .providers: "Refresh provider version and authentication status"
        case .history, .analytics, .collection: "Refresh"
        case .settings: nil
        }
    }

    /// Tabs shown in the in-window navigation surface.
    /// `.settings` is reachable from both the sidebar (this list) and the macOS Settings scene (⌘,).
    static let navTabs: [AppTab] = [.dashboard, .today, .tomorrow, .calendar, .history, .analytics, .collection, .logs, .providers, .settings]

    struct SidebarSection: Identifiable {
        let title: String
        let tabs: [AppTab]
        var id: String { title }
    }

    static let navSections: [SidebarSection] = [
        SidebarSection(title: "Overview", tabs: [.dashboard]),
        SidebarSection(title: "Calendar", tabs: [.today, .tomorrow, .calendar]),
        SidebarSection(title: "Activity", tabs: [.history, .analytics, .logs]),
        SidebarSection(title: "App",      tabs: [.providers, .collection, .settings])
    ]
}
