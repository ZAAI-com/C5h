import SwiftUI
import C5hCore

struct ActualWindowBlockView: View {
    let window: ActualWindow5h
    let history: UsageHistorySeries?
    var now: Date = .now
    let columnWidth: CGFloat
    let layout: CalendarLayoutConfig
    var visibleDurationSeconds: Int? = nil
    var clipsTop: Bool = false
    var clipsBottom: Bool = false
    var compact: Bool = false
    /// The block's visible top time (the start of the segment rendered in this
    /// column). Used to convert a usage reading's capture time into a vertical
    /// offset inside the block. For cross-midnight segments this is the clamped
    /// (midnight) start, matching the block's on-screen position. Unused by the
    /// condensed Week layout.
    var segmentStart: Date = .distantPast
    /// Display-only bounds used when a reset clips an earlier persisted window.
    /// Storage still keeps the provider-reported window; the calendar labels the
    /// segment users can see.
    var displayStart: Date? = nil
    var displayEnd: Date? = nil
    /// True only when `displayEnd` is a detected quota *reset* boundary; drives
    /// the neutral reset glyph at the end corner. A rolloff-clipped end (the limit
    /// went inactive with no reset) leaves this false.
    var marksResetEnd: Bool = false
    /// When true, the block uses the condensed Week-overview layout: a bold start
    /// time pinned top-left, with the 5h and 7d usage lines sitting directly above
    /// a bold end time at the bottom-left. The Day view (Today/Tomorrow) keeps the
    /// default full layout with start/end/current time-anchored usage readings.
    var condensed: Bool = false
    /// Explicit block width, used when overlapping windows are packed into lanes so
    /// each lane gets an equal slice. When `nil`, the block keeps its default width
    /// (`columnWidth * actualBlockWidthRatio`, or the full `columnWidth` when
    /// `compact`).
    var widthOverride: CGFloat? = nil
    /// When true, the window was derived from a detected quota reset (e.g. a Claude
    /// tier change reset the 5h window early). Marked with a subtle neutral glyph.
    var isReset: Bool = false
    /// Top of the block's frame in column coordinates, anchored to its visible start time.
    var renderedTopOffset: CGFloat? = nil

    var body: some View {
        let duration = visibleDurationSeconds ?? window.durationSeconds
        let height = CalendarPositioning.blockHeight(
            durationSeconds: duration,
            pixelsPerMinute: layout.pixelsPerMinute
        )
        // The single rendered now-line offset, consumed by both the drawn line
        // and the usage-row collision check so the label dodges the line
        // exactly where it is rendered.
        let nowY = renderedNowLineOffset(height: height)
        let density = BlockDensity.forHeight(height, compact: compact)
        let radius = layout.blockCornerRadius
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: clipsTop ? 0 : radius,
            bottomLeadingRadius: clipsBottom ? 0 : radius,
            bottomTrailingRadius: clipsBottom ? 0 : radius,
            topTrailingRadius: clipsTop ? 0 : radius,
            style: .continuous
        )
        let width = widthOverride ?? (compact ? columnWidth : columnWidth * layout.actualBlockWidthRatio)
        let pad: CGFloat = compact ? 3 : 6
        let contentWidth = max(0, width - 2 * pad)

        // Cross-midnight clipping keeps real bounds; reset clipping supplies
        // display bounds so the earlier window stops where the new one starts.
        let shownStart = displayStart ?? window.startAt
        let shownEnd = displayEnd ?? window.endAt
        let marksResetStart = isReset
        let visibleStart = effectiveSegmentStart
        let usageAnchor = min(shownEnd, now)
        let isPast = shownEnd <= now
        let isCurrent = shownStart <= now && now < shownEnd
        // Readings are scoped to snapshots reporting this window's own reset
        // end, so a re-anchored adjacent window (e.g. a tier change) cannot pin
        // a foreign reading inside this block even when its capture time falls
        // inside the block's range.
        let scopedHistory = window.hasProviderAnchoredUsageWindow
            ? history?.scoped(toFiveHourWindowEndingAt: window.endAt)
            : history
        let condensedSevenD = shownEnd > now
            ? nil
            : Self.meaningfulSevenDay(scopedHistory?.sevenDayPercent(at: shownEnd)?.value)
        let condensed5h: (value: Double, asOf: Date)? = shownStart > now
            ? nil
            : scopedHistory?.fiveHourPercent(at: usageAnchor)
        // Day view: the "opening" reading shown beside the start time, taken from
        // the first snapshot captured at or just after the window opened.
        let openReadingRaw = shownStart > now
            ? nil
            : scopedHistory?.openingReading(at: shownStart, within: Self.openingWindowSeconds)
        // Day view: the "closing" reading shown beside the end time on a completed
        // window: the latest in-window snapshot at or before the end (targets the
        // last few minutes, falling back to the most recent earlier reading). A
        // provider-anchored window searches up to its real end, so a reset-clipped
        // block still shows the cap it hit after the clip boundary but before the
        // reset was detected; scoping guarantees no foreign readings leak in.
        let closeReading = isPast
            ? (window.hasProviderAnchoredUsageWindow
                ? scopedHistory?.usageReading(atOrBefore: window.endAt, notBefore: visibleStart)
                : history?.usageReading(atOrBefore: shownEnd, notBefore: visibleStart))
            : nil
        // Suppress the opening annotation when it is the same capture as the close
        // (single-reading window) so the value isn't shown at both corners.
        let openReading = openReadingRaw.map(\.capturedAt) == closeReading.map(\.capturedAt)
            ? nil
            : openReadingRaw
        // Day view: a floating, time-anchored row. A current window shows the
        // latest reading once it is at least 5 min past the start; a completed
        // window marks the moment 5h first hit 100%.
        let floatingReading = Self.floatingReading(
            history: scopedHistory,
            isCurrent: isCurrent,
            isPast: isPast,
            shownStart: shownStart,
            shownEnd: shownEnd,
            visibleStart: visibleStart,
            usageAnchor: usageAnchor
        )

        Group {
            if condensed {
                condensedOverlay(
                    shownStart: shownStart,
                    shownEnd: shownEnd,
                    marksResetStart: false,
                    marksResetEnd: false,
                    endSevenD: condensedSevenD,
                    fiveHour: condensed5h
                )
                .padding(pad)
            } else {
                ZStack(alignment: .topLeading) {
                    cornersOverlay(
                        shownStart: shownStart,
                        shownEnd: shownEnd,
                        marksResetStart: marksResetStart,
                        marksResetEnd: marksResetEnd,
                        openReading: openReading,
                        closeReading: closeReading,
                        contentWidth: contentWidth,
                        density: density
                    )
                    .padding(pad)
                    if density.showsCenter, let reading = floatingReading {
                        let cornerHeights = cornerRowsHeight(
                            shownStart: shownStart,
                            shownEnd: shownEnd,
                            openReading: openReading,
                            closeReading: closeReading,
                            density: density,
                            contentWidth: contentWidth
                        )
                        let regularHeight = usageRowHeight(reading: reading, contentWidth: contentWidth)
                        let shortModels = shortLineModels(for: reading, contentWidth: contentWidth)
                        let style = CalendarPositioning.floatingUsageRowStyle(
                            regularHeight: regularHeight,
                            lineHeight: labelLineHeight,
                            availableHeight: height - 2 * pad - cornerHeights.top - cornerHeights.bottom,
                            shortLineFitsWidth: shortModels != nil
                        )
                        if style != .hidden {
                            Group {
                                if style == .regular {
                                    usageRow(
                                        reading: reading,
                                        pad: pad,
                                        contentWidth: contentWidth
                                    )
                                } else {
                                    shortUsageRow(
                                        reading: reading,
                                        models: shortModels ?? [],
                                        pad: pad,
                                        contentWidth: contentWidth
                                    )
                                }
                            }
                            .offset(y: usageRowOffset(
                                capturedAt: reading.capturedAt,
                                rowHeight: style == .regular ? regularHeight : labelLineHeight,
                                height: height,
                                nowY: nowY,
                                pad: pad,
                                topReservedHeight: cornerHeights.top,
                                bottomReservedHeight: cornerHeights.bottom
                            ))
                        }
                    }
                }
            }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .background {
            ZStack(alignment: .top) {
                shape.fill(brandColor)
                shape.strokeBorder(Color.white.opacity(0.9), lineWidth: 1)
                    .allowsHitTesting(false)
                nowLine(nowY: nowY)
            }
        }
        .clipShape(shape)
        .foregroundStyle(.white)
    }

    /// The single rendered now-line offset for this block, or `nil` when the
    /// line is not drawn here. `yOffset` is time-of-day only, so without a day
    /// guard a block on a non-today column (Week view, or a navigated Day)
    /// whose clock-time span contains the current time would report a stray
    /// line. This mirrors the column-level guard in ProviderColumnView. The
    /// offset derives from the rendered block top (honoring `renderedTopOffset`
    /// from vertical stacking) and is returned only when it falls inside the
    /// block's visible span, which folds the old visibility test into this one
    /// definition.
    private func renderedNowLineOffset(height: CGFloat) -> CGFloat? {
        guard Calendar.current.isDate(effectiveSegmentStart, inSameDayAs: now) else { return nil }
        let ppm = layout.pixelsPerMinute
        let blockTop = renderedTopOffset
            ?? CalendarPositioning.yOffset(for: effectiveSegmentStart, pixelsPerMinute: ppm)
        let y = CalendarPositioning.nowLineOffset(inBlockTop: blockTop, now: now, pixelsPerMinute: ppm)
        return (0...height).contains(y) ? y : nil
    }

    /// The red current-time line, drawn in the block's background layer so it
    /// sits above the colored fill and border but behind the white text.
    /// `nowY` comes from `renderedNowLineOffset(height:)`; `nil` means the
    /// line is not drawn in this block.
    @ViewBuilder
    private func nowLine(nowY: CGFloat?) -> some View {
        if let nowY {
            Rectangle()
                .fill(Color.red)
                .frame(height: 1)
                .offset(y: nowY)
                .allowsHitTesting(false)
        }
    }

    /// Subtle, neutral marker for a quota reset boundary. Deliberately plain (no
    /// plan name, no text) so it reads as a reset indicator only.
    private var resetGlyph: some View {
        Image(systemName: "arrow.triangle.2.circlepath")
            .font(.system(size: compact ? 8 : 9, weight: .semibold))
            .foregroundStyle(.white.opacity(0.7))
            .allowsHitTesting(false)
    }

    /// Start time pinned top-left and end time bottom-left, with any boundary
    /// usage readings stacked below their time labels.
    private func cornersOverlay(
        shownStart: Date,
        shownEnd: Date,
        marksResetStart: Bool,
        marksResetEnd: Bool,
        openReading: (capturedAt: Date, fiveHour: Double?, sevenDay: Double?)?,
        closeReading: (capturedAt: Date, fiveHour: Double, sevenDay: Double?)?,
        contentWidth: CGFloat,
        density: BlockDensity
    ) -> some View {
        // A minimal block shows only this top label. When it is the tail of a
        // window that began on a previous day (clipped at the top), the start
        // time is not on the displayed day, so show the end (the only boundary
        // that is) instead.
        let showsEndOnly = density == .minimal && clipsTop
        return VStack(spacing: 0) {
            usageReadingRow(
                timeText: BlockFormatters.formatTime(showsEndOnly ? shownEnd : shownStart),
                showsResetGlyph: showsEndOnly ? marksResetEnd : marksResetStart,
                fiveHour: density.showsBottomCorners ? openReading?.fiveHour : nil,
                sevenDay: density.showsBottomCorners ? openReading?.sevenDay : nil,
                models: density.showsBottomCorners ? modelSevenDay(at: openReading?.capturedAt) : [:],
                showFiveHourWhenZero: false,
                contentWidth: contentWidth
            )
            Spacer(minLength: 0)
            if density.showsBottomCorners {
                usageReadingRow(
                    timeText: BlockFormatters.formatTime(shownEnd),
                    showsResetGlyph: marksResetEnd,
                    fiveHour: closeReading?.fiveHour,
                    sevenDay: closeReading?.sevenDay,
                    models: modelSevenDay(at: closeReading?.capturedAt),
                    showFiveHourWhenZero: true,
                    contentWidth: contentWidth
                )
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Week overview: bold start time pinned top-left, then the 5h and 7d usage
    /// lines sitting directly above a bold end time at the bottom-left.
    private func condensedOverlay(
        shownStart: Date,
        shownEnd: Date,
        marksResetStart: Bool,
        marksResetEnd: Bool,
        endSevenD: Double?,
        fiveHour: (value: Double, asOf: Date)?
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            timeLabel(
                BlockFormatters.formatTime(shownStart),
                weight: .bold,
                showsResetGlyph: marksResetStart
            )
            Spacer(minLength: 0)
            if let p = fiveHour {
                usageMetricLabel("5h", value: p.value)
            }
            if let v = endSevenD {
                usageMetricLabel("7d", value: v)
            }
            timeLabel(
                BlockFormatters.formatTime(shownEnd),
                weight: .bold,
                showsResetGlyph: marksResetEnd
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func cornerText(
        _ string: String,
        weight: Font.Weight = .regular,
        alignment: TextAlignment = .leading
    ) -> some View {
        Text(string)
            .font(.system(size: compact ? 9 : 10, weight: weight))
            .multilineTextAlignment(alignment)
            .monospacedDigit()
    }

    private func timeLabel(
        _ string: String,
        weight: Font.Weight = .regular,
        showsResetGlyph: Bool
    ) -> some View {
        HStack(spacing: compact ? 2 : 3) {
            cornerText(string, weight: weight)
            if showsResetGlyph {
                resetGlyph
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    /// Estimated line height of a reading label, used to clamp it inside the
    /// block and clear of the start/end corner times.
    private var labelLineHeight: CGFloat { compact ? 12 : 14 }

    private var usageFontSize: CGFloat { compact ? 9 : 10 }

    /// Day view row: preserve the old left/middle/right row when there is enough
    /// width, and stack the metrics only when the row would collide.
    ///
    /// Model-scoped weekly readings ("Fable 7d") sit between 5h and 7d, and
    /// only on a single-line row that still fits with them: they never add a
    /// line, so row heights do not depend on them.
    @ViewBuilder
    private func usageReadingRow(
        timeText: String,
        showsResetGlyph: Bool = false,
        fiveHour: Double?,
        sevenDay: Double?,
        models: [String: Double] = [:],
        showFiveHourWhenZero: Bool,
        contentWidth: CGFloat
    ) -> some View {
        let five = Self.visibleFiveHour(
            fiveHour,
            showFiveHourWhenZero: showFiveHourWhenZero
        )
        let seven = Self.meaningfulSevenDay(sevenDay)
        if usesSingleLineUsageRow(
            timeText: timeText,
            fiveHour: five,
            sevenDay: seven,
            contentWidth: contentWidth
        ) {
            let orderedModels = BlockFormatters.orderedModels(models)
            let shownModels = usesSingleLineUsageRow(
                timeText: timeText,
                fiveHour: five,
                sevenDay: seven,
                models: orderedModels,
                contentWidth: contentWidth
            ) ? orderedModels : []
            ZStack(alignment: .leading) {
                timeLabel(
                    timeText,
                    weight: .semibold,
                    showsResetGlyph: showsResetGlyph
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                if let five {
                    usageMetricLabel("5h usage", value: five)
                        .offset(x: contentWidth / 2)
                }
                if seven != nil || !shownModels.isEmpty {
                    HStack(spacing: metricSpacing) {
                        ForEach(shownModels, id: \.model) { reading in
                            usageMetricLabel(
                                BlockFormatters.modelSevenDayLabel(reading.model),
                                value: reading.used
                            )
                        }
                        if let seven {
                            usageMetricLabel("7d usage", value: seven)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(width: contentWidth, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 0) {
                timeLabel(
                    timeText,
                    weight: .semibold,
                    showsResetGlyph: showsResetGlyph
                )
                if let five {
                    usageMetricLabel("5h usage", value: five)
                }
                if let seven {
                    usageMetricLabel("7d usage", value: seven)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .frame(maxWidth: contentWidth, alignment: .leading)
        }
    }

    private func usageLineCount(
        timeText: String,
        fiveHour: Double?,
        sevenDay: Double?,
        showFiveHourWhenZero: Bool,
        contentWidth: CGFloat
    ) -> Int {
        let five = Self.visibleFiveHour(
            fiveHour,
            showFiveHourWhenZero: showFiveHourWhenZero
        )
        let seven = Self.meaningfulSevenDay(sevenDay)
        if usesSingleLineUsageRow(
            timeText: timeText,
            fiveHour: five,
            sevenDay: seven,
            contentWidth: contentWidth
        ) {
            return 1
        }
        return 1 + (five != nil ? 1 : 0) + (seven != nil ? 1 : 0)
    }

    private func usageRowHeight(
        timeText: String,
        fiveHour: Double?,
        sevenDay: Double?,
        showFiveHourWhenZero: Bool,
        contentWidth: CGFloat
    ) -> CGFloat {
        labelLineHeight * CGFloat(usageLineCount(
            timeText: timeText,
            fiveHour: fiveHour,
            sevenDay: sevenDay,
            showFiveHourWhenZero: showFiveHourWhenZero,
            contentWidth: contentWidth
        ))
    }

    private func cornerRowsHeight(
        shownStart: Date,
        shownEnd: Date,
        openReading: (capturedAt: Date, fiveHour: Double?, sevenDay: Double?)?,
        closeReading: (capturedAt: Date, fiveHour: Double, sevenDay: Double?)?,
        density: BlockDensity,
        contentWidth: CGFloat
    ) -> (top: CGFloat, bottom: CGFloat) {
        guard density.showsBottomCorners else {
            return (labelLineHeight, 0)
        }
        return (
            usageRowHeight(
                timeText: BlockFormatters.formatTime(shownStart),
                fiveHour: openReading?.fiveHour,
                sevenDay: openReading?.sevenDay,
                showFiveHourWhenZero: false,
                contentWidth: contentWidth
            ),
            usageRowHeight(
                timeText: BlockFormatters.formatTime(shownEnd),
                fiveHour: closeReading?.fiveHour,
                sevenDay: closeReading?.sevenDay,
                showFiveHourWhenZero: true,
                contentWidth: contentWidth
            )
        )
    }

    /// Day view: one time-anchored usage row. The reading's captured time stays
    /// above the separate 5h/7d usage lines.
    private func usageRow(
        reading: (capturedAt: Date, fiveHour: Double, sevenDay: Double?),
        pad: CGFloat,
        contentWidth: CGFloat
    ) -> some View {
        usageReadingRow(
            timeText: BlockFormatters.formatTime(reading.capturedAt),
            showsResetGlyph: false,
            fiveHour: reading.fiveHour,
            sevenDay: reading.sevenDay,
            models: modelSevenDay(at: reading.capturedAt),
            showFiveHourWhenZero: true,
            contentWidth: contentWidth
        )
        .padding(.horizontal, pad)
    }

    /// The floating row squeezed onto one line with the short "5h" / "7d"
    /// labels, for a block too short for its usual layout.
    private func shortUsageRow(
        reading: (capturedAt: Date, fiveHour: Double, sevenDay: Double?),
        models: [(model: String, used: Double)],
        pad: CGFloat,
        contentWidth: CGFloat
    ) -> some View {
        HStack(spacing: metricSpacing) {
            timeLabel(
                BlockFormatters.formatTime(reading.capturedAt),
                weight: .semibold,
                showsResetGlyph: false
            )
            Spacer(minLength: 0)
            usageMetricLabel("5h", value: reading.fiveHour)
            ForEach(models, id: \.model) { model in
                usageMetricLabel(BlockFormatters.modelSevenDayLabel(model.model), value: model.used)
            }
            if let seven = Self.meaningfulSevenDay(reading.sevenDay) {
                usageMetricLabel("7d", value: seven)
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .frame(width: contentWidth, alignment: .leading)
        .padding(.horizontal, pad)
    }

    /// The model readings ("Fable 7d") a short-label floating row can carry,
    /// or nil when the row does not fit the width even without them. Like the
    /// usual rows, models are kept only when they fit on the line.
    private func shortLineModels(
        for reading: (capturedAt: Date, fiveHour: Double, sevenDay: Double?),
        contentWidth: CGFloat
    ) -> [(model: String, used: Double)]? {
        func fits(_ models: [(model: String, used: Double)]) -> Bool {
            let gap: CGFloat = compact ? 10 : 16
            let timeWidth = estimatedTextWidth(BlockFormatters.formatTime(reading.capturedAt)) + (compact ? 10 : 12)
            let fiveWidth = estimatedTextWidth(BlockFormatters.usageMetricString(label: "5h", value: reading.fiveHour))
            let trailingWidth = BlockFormatters.trailingMetricsWidth(
                models: models,
                sevenDay: Self.meaningfulSevenDay(reading.sevenDay),
                sevenDayLabel: "7d",
                fontSize: usageFontSize,
                spacing: metricSpacing
            )
            return contentWidth >= timeWidth + gap + fiveWidth + metricSpacing + trailingWidth
        }
        let models = BlockFormatters.orderedModels(modelSevenDay(at: reading.capturedAt))
        if !models.isEmpty, fits(models) { return models }
        return fits([]) ? [] : nil
    }

    /// Rendered height of the floating usage row.
    private func usageRowHeight(
        reading: (capturedAt: Date, fiveHour: Double, sevenDay: Double?),
        contentWidth: CGFloat
    ) -> CGFloat {
        usageRowHeight(
            timeText: BlockFormatters.formatTime(reading.capturedAt),
            fiveHour: reading.fiveHour,
            sevenDay: reading.sevenDay,
            showFiveHourWhenZero: true,
            contentWidth: contentWidth
        )
    }

    /// Whether the time, 5h (from the middle) and the right-aligned readings
    /// (`models`, then 7d) fit on one line without colliding.
    private func usesSingleLineUsageRow(
        timeText: String,
        fiveHour: Double?,
        sevenDay: Double?,
        models: [(model: String, used: Double)] = [],
        contentWidth: CGFloat
    ) -> Bool {
        guard fiveHour != nil || sevenDay != nil || !models.isEmpty else { return true }
        let gap: CGFloat = compact ? 10 : 16
        let timeWidth = estimatedTextWidth(timeText) + (compact ? 10 : 12)
        let fiveWidth = fiveHour.map { estimatedTextWidth(BlockFormatters.usageMetricString(label: "5h usage", value: $0)) } ?? 0
        let trailingWidth = BlockFormatters.trailingMetricsWidth(
            models: models,
            sevenDay: sevenDay,
            fontSize: usageFontSize,
            spacing: metricSpacing
        )
        let hasTrailing = sevenDay != nil || !models.isEmpty

        if fiveHour != nil, hasTrailing {
            return contentWidth >= max(
                timeWidth + gap + fiveWidth,
                2 * (fiveWidth + trailingWidth + gap)
            )
        }
        if fiveHour != nil {
            return contentWidth >= max(
                timeWidth + gap + fiveWidth,
                2 * (fiveWidth + gap)
            )
        }
        return contentWidth >= timeWidth + gap + trailingWidth
    }

    private func estimatedTextWidth(_ text: String) -> CGFloat {
        BlockFormatters.estimatedTextWidth(text, fontSize: usageFontSize)
    }

    /// Space between two right-aligned readings on one row.
    private var metricSpacing: CGFloat { compact ? 6 : 10 }

    /// Model-scoped weekly readings of the snapshot captured at `capturedAt`.
    private func modelSevenDay(at capturedAt: Date?) -> [String: Double] {
        capturedAt.flatMap { history?.modelSevenDay(at: $0) } ?? [:]
    }

    /// Vertical bounds shared by the anchored placement and the now-line
    /// avoidance, so both provably use identical limits: the row must stay
    /// inside the block, clear of the padding and the reserved corner rows.
    private func usageRowBounds(
        height: CGFloat,
        rowHeight: CGFloat,
        pad: CGFloat,
        topReservedHeight: CGFloat,
        bottomReservedHeight: CGFloat
    ) -> (min: CGFloat, max: CGFloat) {
        let minOffset = pad + topReservedHeight
        let maxOffset = max(minOffset, height - pad - bottomReservedHeight - rowHeight)
        return (minOffset, maxOffset)
    }

    /// Vertical offset (from the block's top edge) that places a reading row so
    /// its center sits at `asOf` on the time scale, clamped to stay inside the
    /// block and clear of the start (top) and end (bottom) corner rows.
    /// `rowHeight` is the row's rendered height. Reading anchors stay on the
    /// logical timeline: the origin is always the time-derived segment top,
    /// never the stacked `renderedTopOffset`.
    private func anchoredOffset(
        forAsOf asOf: Date,
        height: CGFloat,
        rowHeight: CGFloat,
        pad: CGFloat,
        topReservedHeight: CGFloat,
        bottomReservedHeight: CGFloat
    ) -> CGFloat {
        let ppm = layout.pixelsPerMinute
        let top = CalendarPositioning.yOffset(for: effectiveSegmentStart, pixelsPerMinute: ppm)
        let raw = CalendarPositioning.yOffset(for: asOf, pixelsPerMinute: ppm) - top
        let bounds = usageRowBounds(
            height: height,
            rowHeight: rowHeight,
            pad: pad,
            topReservedHeight: topReservedHeight,
            bottomReservedHeight: bottomReservedHeight
        )
        return min(max(raw - rowHeight / 2, bounds.min), bounds.max)
    }

    /// Like `anchoredOffset`, but for a block whose rendered now line falls
    /// inside it (`nowY != nil`) moves the usage row clear of the red line,
    /// preferring the space above it and falling below only when the upper
    /// side has no room. The pure decision lives in
    /// `CalendarPositioning.usageRowOffsetAvoidingNowLine` so it is testable.
    private func usageRowOffset(
        capturedAt: Date,
        rowHeight: CGFloat,
        height: CGFloat,
        nowY: CGFloat?,
        pad: CGFloat,
        topReservedHeight: CGFloat,
        bottomReservedHeight: CGFloat
    ) -> CGFloat {
        let preferred = anchoredOffset(
            forAsOf: capturedAt,
            height: height,
            rowHeight: rowHeight,
            pad: pad,
            topReservedHeight: topReservedHeight,
            bottomReservedHeight: bottomReservedHeight
        )
        let bounds = usageRowBounds(
            height: height,
            rowHeight: rowHeight,
            pad: pad,
            topReservedHeight: topReservedHeight,
            bottomReservedHeight: bottomReservedHeight
        )
        return CalendarPositioning.usageRowOffsetAvoidingNowLine(
            preferred: preferred,
            rowHeight: rowHeight,
            nowY: nowY,
            minOffset: bounds.min,
            maxOffset: bounds.max,
            gap: 4
        )
    }

    /// Returns the 7d value whenever the snapshot carried one, including readings
    /// that round to 0%. Only a missing reading (`nil`, i.e. the provider
    /// reported no 7d window) is hidden, so we never fabricate a `7d usage 0%`
    /// from absent data.
    private static func meaningfulSevenDay(_ value: Double?) -> Double? {
        value
    }

    private func usageMetricLabel(_ label: String, value: Double) -> some View {
        BlockFormatters.usageMetricText(label: label, value: value, size: usageFontSize)
    }

    private static func visibleFiveHour(
        _ value: Double?,
        showFiveHourWhenZero: Bool
    ) -> Double? {
        guard let value else { return nil }
        if showFiveHourWhenZero { return value }
        return value.rounded() >= 1 ? value : nil
    }

    /// Window after the start within which the "opening" reading is captured.
    private static let openingWindowSeconds: TimeInterval = 4 * 60
    /// Minimum age past the start before a current window's latest reading is
    /// shown as a floating row, keeping it clear of the opening annotation.
    private static let middleLeadSeconds: TimeInterval = 5 * 60

    /// The floating, time-anchored reading for the Day view. A current window
    /// at the cap freezes at the start of the trailing run of 100% readings so
    /// the row stops sliding to each new poll, and unpins when a later reading
    /// drops below 100% (a same-window re-baseline, e.g. extra usage bought
    /// mid-window). While below 100% it shows its latest in-window reading once
    /// that reading is at least `middleLeadSeconds` past the start. A completed
    /// window marks the trailing capped run the same way. Future windows show
    /// nothing.
    private static func floatingReading(
        history: UsageHistorySeries?,
        isCurrent: Bool,
        isPast: Bool,
        shownStart: Date,
        shownEnd: Date,
        visibleStart: Date,
        usageAnchor: Date
    ) -> (capturedAt: Date, fiveHour: Double, sevenDay: Double?)? {
        if isCurrent {
            // Freeze the row at the start of the trailing capped run while the
            // cap still holds. Below 100%, keep showing the live latest reading.
            if let capped = history?.trailingFiveHourRunStart(
                reaching: 100,
                from: visibleStart,
                to: usageAnchor
            ) {
                return capped
            }
            guard let latest = history?.usageReading(atOrBefore: usageAnchor, notBefore: visibleStart),
                  latest.capturedAt >= shownStart.addingTimeInterval(middleLeadSeconds)
            else { return nil }
            return latest
        }
        if isPast {
            return history?.trailingFiveHourRunStart(reaching: 100, from: visibleStart, to: shownEnd)
        }
        return nil
    }

    private var effectiveSegmentStart: Date {
        segmentStart == .distantPast ? window.startAt : segmentStart
    }

    private var brandColor: Color {
        C5hColors.tintForProvider(window.providerID)
    }
}
