import SwiftUI
import C5hCore

struct WeeklyWindowBlockView: View {
    let window: ActualWindow7d
    let history: UsageHistorySeries?
    var now: Date = .now
    let columnWidth: CGFloat
    let layout: CalendarLayoutConfig
    let visibleDurationSeconds: Int
    let clipsTop: Bool
    let clipsBottom: Bool
    let segmentStart: Date

    /// Estimated rendered height of one reading row, used to clamp rows inside the
    /// block and to keep two closely-timed readings from overlapping.
    private static let rowHeight: CGFloat = 14
    private static let fontSize: CGFloat = 10
    /// Space between the time and the readings, and between two readings.
    private static let timeGap: CGFloat = 16
    private static let metricSpacing: CGFloat = 10
    /// How far a row's text may shrink to fit. A reading drawn alone (no time
    /// beside it) can use it to fit, since it has the whole row to itself.
    private static let minimumScale: CGFloat = 0.8

    /// A real 7d reading placed at a vertical offset inside the block, with the
    /// model-scoped weekly readings ("Fable 7d") captured alongside it when the
    /// row has room for them.
    private struct PlacedRow: Hashable {
        let capturedAt: Date
        let used: Double
        let models: [String: Double]
        let offset: CGFloat
    }

    /// What a reading row shows. One style applies to every row of a block so
    /// its rows read alike: the widest style whose estimate fits every row.
    /// Narrow columns (the Week view) drop the parts in `fallbacks` order
    /// instead of drawing the time and the reading over each other. The row's
    /// height in the band already places it in time, so the clock time goes
    /// before the "7d" tag does.
    private struct RowStyle: Equatable {
        let showsTime: Bool
        /// "7d usage", "7d", or empty for the bare percentage.
        let label: String
        let showsModels: Bool

        static let withModels = RowStyle(showsTime: true, label: "7d usage", showsModels: true)
        static let fallbacks: [RowStyle] = [
            RowStyle(showsTime: true, label: "7d usage", showsModels: false),
            RowStyle(showsTime: true, label: "7d", showsModels: false),
            RowStyle(showsTime: false, label: "7d usage", showsModels: false),
            RowStyle(showsTime: false, label: "7d", showsModels: false),
            RowStyle(showsTime: false, label: "", showsModels: false),
        ]
    }

    var body: some View {
        let height = CalendarPositioning.blockHeight(
            durationSeconds: visibleDurationSeconds,
            pixelsPerMinute: layout.pixelsPerMinute
        )
        let radius = layout.blockCornerRadius
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: clipsTop ? 0 : radius,
            bottomLeadingRadius: clipsBottom ? 0 : radius,
            bottomTrailingRadius: clipsBottom ? 0 : radius,
            topTrailingRadius: clipsTop ? 0 : radius,
            style: .continuous
        )
        let width = max(0, columnWidth - 4)
        let pad: CGFloat = 6
        let contentWidth = max(0, width - 2 * pad)
        let scopedHistory = history?.scoped(toWeeklyWindowEndingAt: window.endAt)
        let segmentEnd = segmentStart.addingTimeInterval(TimeInterval(visibleDurationSeconds))
        let (rows, style) = placedRows(
            scopedHistory: scopedHistory,
            segmentEnd: segmentEnd,
            height: height,
            pad: pad,
            contentWidth: contentWidth
        )

        // Selection bubbles to the column. Keep reading rows hit-testable so
        // provider-reported over-limit readings can expose their help text.
        ZStack(alignment: .topLeading) {
            shape
                .fill(C5hColors.tintForProvider(window.providerID).opacity(0.12))
                .overlay {
                    shape.strokeBorder(
                        C5hColors.tintForProvider(window.providerID).opacity(0.35),
                        lineWidth: 1
                    )
                }

            ForEach(rows, id: \.self) { row in
                usageReadingRow(row, style: style, contentWidth: contentWidth)
                .padding(.horizontal, pad)
                .offset(y: row.offset)
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .clipShape(shape)
    }

    /// One reading row styled like the 5h block: the clock time the usage command
    /// ran on the left and its "7d usage X%" reading on the right, preceded by
    /// any model-scoped weekly readings ("Fable 7d X%"). There is no 5h column:
    /// 5h usage, when the provider has a 5h limit, lives on the 5h blocks drawn
    /// over this one. `style` trims the row to the block's width.
    private func usageReadingRow(
        _ row: PlacedRow,
        style: RowStyle,
        contentWidth: CGFloat
    ) -> some View {
        ZStack(alignment: .leading) {
            if style.showsTime {
                Text(BlockFormatters.formatTime(row.capturedAt))
                    .font(.system(size: Self.fontSize, weight: .semibold))
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: Self.metricSpacing) {
                if style.showsModels {
                    ForEach(BlockFormatters.orderedModels(row.models), id: \.model) { reading in
                        BlockFormatters.usageMetricText(
                            label: BlockFormatters.modelSevenDayLabel(reading.model),
                            value: reading.used,
                            size: Self.fontSize
                        )
                    }
                }
                BlockFormatters.usageMetricText(label: style.label, value: row.used, size: Self.fontSize)
            }
            .frame(maxWidth: .infinity, alignment: style.showsTime ? .trailing : .leading)
        }
        .lineLimit(1)
        .minimumScaleFactor(Self.minimumScale)
        .frame(width: contentWidth, alignment: .leading)
        .foregroundStyle(C5hColors.fgSecondary)
    }

    /// The reading rows to draw: one per real usage-command reading captured in the
    /// past, visible part of the segment. Future time carries no measured usage, so
    /// the segment is clipped at `now` (a fully-future segment, e.g. the Tomorrow
    /// column, yields no rows and leaves only the translucent band). When two
    /// readings land closer than a row height, the later (fresher) one wins so dense
    /// polling can never stack overlapping rows.
    ///
    /// Model-scoped weekly readings are shown only when every row still fits on
    /// one line with them; otherwise the whole block drops them (and no longer
    /// starts a row on a change in them alone). Without them, the block takes
    /// the widest `RowStyle.fallbacks` entry that fits every row.
    private func placedRows(
        scopedHistory: UsageHistorySeries?,
        segmentEnd: Date,
        height: CGFloat,
        pad: CGFloat,
        contentWidth: CGFloat
    ) -> (rows: [PlacedRow], style: RowStyle) {
        let visibleEnd = min(segmentEnd, now)
        guard visibleEnd > segmentStart, let scopedHistory else { return ([], .withModels) }
        let interval = DateInterval(start: segmentStart, end: visibleEnd)
        let withModels = placedRows(
            readings: scopedHistory.weeklyReadings(in: interval, distinguishingModels: true),
            models: { scopedHistory.modelSevenDay(at: $0) },
            height: height,
            pad: pad
        )
        if withModels.allSatisfy({ fits($0, style: .withModels, contentWidth: contentWidth) }) {
            return (withModels, .withModels)
        }
        let plain = placedRows(
            readings: scopedHistory.weeklyReadings(in: interval),
            models: { _ in [:] },
            height: height,
            pad: pad
        )
        let style = RowStyle.fallbacks.first { style in
            plain.allSatisfy { fits($0, style: style, contentWidth: contentWidth) }
        } ?? RowStyle.fallbacks[RowStyle.fallbacks.count - 1]
        return (plain, style)
    }

    private func placedRows(
        readings: [(capturedAt: Date, used: Double)],
        models: (Date) -> [String: Double],
        height: CGFloat,
        pad: CGFloat
    ) -> [PlacedRow] {
        var placed: [PlacedRow] = []
        for reading in readings {
            let offset = rowOffset(for: reading.capturedAt, height: height, pad: pad)
            let row = PlacedRow(
                capturedAt: reading.capturedAt,
                used: reading.used,
                models: models(reading.capturedAt),
                offset: offset
            )
            // Offsets are non-decreasing in capture time, so replacing the last row
            // keeps the gap to the row before it and surfaces the freshest reading in
            // an over-dense cluster.
            if let last = placed.last, offset - last.offset < Self.rowHeight {
                placed[placed.count - 1] = row
            } else {
                placed.append(row)
            }
        }
        return placed
    }

    /// Whether the row, drawn in `style`, fits on one line.
    private func fits(_ row: PlacedRow, style: RowStyle, contentWidth: CGFloat) -> Bool {
        let readingsWidth = BlockFormatters.trailingMetricsWidth(
            models: style.showsModels ? BlockFormatters.orderedModels(row.models) : [],
            sevenDay: row.used,
            sevenDayLabel: style.label,
            fontSize: Self.fontSize,
            spacing: Self.metricSpacing
        )
        guard style.showsTime else { return contentWidth >= readingsWidth * Self.minimumScale }
        let timeWidth = BlockFormatters.estimatedTextWidth(
            BlockFormatters.formatTime(row.capturedAt),
            fontSize: Self.fontSize
        ) + 12
        return contentWidth >= timeWidth + Self.timeGap + readingsWidth
    }

    /// Vertical offset of a reading row from the block's top edge, clamped to keep
    /// the row inside the block.
    private func rowOffset(for time: Date, height: CGFloat, pad: CGFloat) -> CGFloat {
        let y = CalendarPositioning.yOffset(
            for: time,
            pixelsPerMinute: layout.pixelsPerMinute
        ) - CalendarPositioning.yOffset(
            for: segmentStart,
            pixelsPerMinute: layout.pixelsPerMinute
        )
        return min(max(y, pad), max(pad, height - Self.rowHeight - pad))
    }
}
