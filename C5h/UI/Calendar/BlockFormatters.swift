import SwiftUI

enum BlockFormatters {
    static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    static func formatTime(_ date: Date) -> String {
        timeFormatter.string(from: date)
    }

    static func formatPercent(_ value: Double) -> String {
        "\(Int(value.rounded()))%"
    }

    /// A usage metric label ("label value") where only the percentage is bold,
    /// e.g. "7d usage 34%". Shared by the 5h and 7d calendar blocks so their
    /// readings render identically. An empty label leaves the bare percentage.
    static func usageMetricString(label: String, value: Double) -> String {
        let reading = label.isEmpty ? formatPercent(value) : "\(label) \(formatPercent(value))"
        return reading + (value > 100 ? " ↑" : "")
    }

    /// Label of a weekly limit that applies to one model only, e.g. "Fable 7d".
    static func modelSevenDayLabel(_ model: String) -> String {
        "\(model) 7d"
    }

    /// Model-scoped weekly readings in display order (by model name).
    static func orderedModels(_ models: [String: Double]) -> [(model: String, used: Double)] {
        models.sorted { $0.key < $1.key }.map { (model: $0.key, used: $0.value) }
    }

    /// Rough rendered width of a usage row string, used to decide whether a
    /// row's readings fit on one line before laying it out.
    static func estimatedTextWidth(_ text: String, fontSize: CGFloat) -> CGFloat {
        CGFloat(text.count) * fontSize * 0.64
    }

    /// Estimated width of the right-aligned readings of a usage row: the
    /// model-scoped weekly readings, then the 7d one, `spacing` apart.
    static func trailingMetricsWidth(
        models: [(model: String, used: Double)],
        sevenDay: Double?,
        sevenDayLabel: String = "7d usage",
        fontSize: CGFloat,
        spacing: CGFloat
    ) -> CGFloat {
        var items = models.map { usageMetricString(label: modelSevenDayLabel($0.model), value: $0.used) }
        if let sevenDay {
            items.append(usageMetricString(label: sevenDayLabel, value: sevenDay))
        }
        let text = items.reduce(0) { $0 + estimatedTextWidth($1, fontSize: fontSize) }
        return text + CGFloat(max(0, items.count - 1)) * spacing
    }

    @ViewBuilder
    static func usageMetricText(label: String, value: Double, size: CGFloat) -> some View {
        let text = styledUsageMetricText(label: label, value: value, size: size)
        if value > 100 {
            text
                .help("Reported usage exceeds 100% of the window allowance. This value is shown as received.")
                .accessibilityLabel("\(label) \(formatPercent(value)), above 100% of the window allowance, as reported")
        } else {
            text
        }
    }

    private static func styledUsageMetricText(label: String, value: Double, size: CGFloat) -> Text {
        let percent = formatPercent(value)
        var text = AttributedString(usageMetricString(label: label, value: value))
        text.font = .system(size: size, weight: .regular)
        if let percentRange = text.range(of: percent) {
            text[percentRange].font = .system(size: size, weight: .semibold)
        }
        return Text(text).monospacedDigit()
    }
}

/// Vertical tiers for how much information fits inside a window block.
/// Computed from block height (day view) or treated as `.small` in compact mode.
enum BlockDensity {
    case minimal       // only TL (start time)
    case corners       // 4 corners only
    case cornersCenter // 4 corners + 2-line center
    case full          // 4 corners + 2-line center + detail line

    static func forHeight(_ height: CGFloat, compact: Bool) -> BlockDensity {
        if compact { return .corners }
        switch height {
        case ..<32:    return .minimal
        case ..<60:    return .corners
        case ..<100:   return .cornersCenter
        default:       return .full
        }
    }

    var showsBottomCorners: Bool {
        switch self {
        case .minimal: return false
        default: return true
        }
    }

    var showsCenter: Bool {
        switch self {
        case .minimal, .corners: return false
        case .cornersCenter, .full: return true
        }
    }

    var showsDetailLine: Bool {
        self == .full
    }
}
