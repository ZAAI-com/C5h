import Foundation

/// Usage limits as shown on the Claude REPL's `/usage` screen.
///
/// The statusLine `rate_limits` payload carries only the account-wide
/// `five_hour` and `seven_day` limits. Model-scoped weekly limits, such as
/// "Current week (Fable)", appear only on this screen, so the usage collector
/// replays the probe's PTY output and stores every section it reads next to
/// the statusLine payload, under `payloadKey`.
public struct ClaudeUsageScreen: Codable, Sendable, Hashable {
    /// Key under which the collector merges a reading into a snapshot's raw
    /// payload. Namespaced so it can never collide with a provider field.
    public static let payloadKey = "c5h_usage_screen"
    /// Scope label of the account-wide weekly limit (the one statusLine also
    /// reports as `seven_day`).
    public static let allModelsScope = "all models"

    public var sections: [ClaudeUsageScreenSection]

    public init(sections: [ClaudeUsageScreenSection]) {
        self.sections = sections
    }

    /// Weekly limits that apply to a single model and had not reset by `date`,
    /// keyed by the scope label as shown (for example "Fable").
    ///
    /// Expired limits are dropped because a stored reading can carry last
    /// week's section: the reader keeps a section seen only in the dialog's
    /// cached first frame, and `resolveReset` accepts a reset up to a day in
    /// the past. Right after a weekly reset that leaves an old "Fable 100%"
    /// behind. There is deliberately no unfiltered variant.
    public func weeklyModelLimits(asOf date: Date) -> [String: RateLimitWindow] {
        var limits: [String: RateLimitWindow] = [:]
        for section in sections where section.period == .week && section.resetsAt > date {
            guard let scope = section.scope, scope != Self.allModelsScope else { continue }
            limits[scope] = section.window
        }
        return limits
    }

    /// Weekly model limits stored in a snapshot's raw payload that had not
    /// reset by `date` (see `weeklyModelLimits(asOf:)`); empty when the payload
    /// has no screen reading or does not parse.
    public static func weeklyModelLimits(fromRawJSON rawJSON: String, asOf date: Date) -> [String: RateLimitWindow] {
        (try? ClaudeUsageStatus.parsePayload(rawJSON))?.usageScreen?.weeklyModelLimits(asOf: date) ?? [:]
    }

    /// Marks a payload the collector built from this screen because Claude
    /// never ran its statusLine hook, so forensics can tell such rows apart.
    public static let sourceKey = "c5h_rate_limits_source"
    public static let sourceValue = "usage_screen"
    /// Set by `reconcile` on the payloads it adjusted, so stored rows say their
    /// `rate_limits` are on the payload's scale and are never lowered twice.
    public static let reconciledKey = "c5h_rate_limits_reconciled"

    /// A statusLine-shaped payload built from the account-wide sections
    /// ("Current session" as `five_hour`, "Current week (all models)" as
    /// `seven_day`), tagged with `sourceKey`. Nil when neither is on screen.
    public var rateLimitsPayload: String? {
        func limit(_ section: ClaudeUsageScreenSection?) -> [String: Any]? {
            section.map { Self.limitObject(used: $0.usedPercentage, resetsAt: $0.resetsAt) }
        }
        var limits: [String: Any] = [:]
        limits["five_hour"] = limit(sections.last { $0.period == .session && $0.scope == nil })
        limits["seven_day"] = limit(sections.last { $0.period == .week && $0.scope == Self.allModelsScope })
        guard !limits.isEmpty,
              let data = try? JSONSerialization.data(
                  withJSONObject: ["rate_limits": limits, Self.sourceKey: Self.sourceValue],
                  options: [.sortedKeys, .withoutEscapingSlashes]
              ) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Whether `snapshot` holds a payload built from the screen
    /// (`rateLimitsPayload`) because Claude never sent its own.
    public static func isScreenSourced(_ snapshot: UsageSnapshot) -> Bool {
        guard snapshot.providerID == .claude,
              let data = snapshot.rawJSON.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return false
        }
        return object[sourceKey] as? String == sourceValue
    }

    /// Puts a screen-only reading on the scale of Claude's own payload, so
    /// mixing the two draws no dips ("71%, 72%, 71%").
    ///
    /// The screen shows the payload's percentage or 1 point more (it rounds
    /// differently), and its reset can read a minute early ("6:59pm"). Usage
    /// never drops within a window, so each limit becomes 1 point lower, but
    /// never lower than `previous`'s reading of the same window (resets within
    /// `UsageFetcher.dedupTolerance`). That value can never sit above the next
    /// real reading. A screen reading below `previous`'s means the window was
    /// re-baselined, and only the 1-point rule applies. The reset snaps to
    /// `previous`'s. The screen's own numbers stay as read under `payloadKey`,
    /// and `reconciledKey` marks the result. Snapshots not built from the
    /// screen, or already reconciled, come back unchanged.
    public static func reconcile(_ snapshot: UsageSnapshot, previous: UsageSnapshot?) -> UsageSnapshot {
        guard isScreenSourced(snapshot),
              let data = snapshot.rawJSON.data(using: .utf8),
              var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              object[reconciledKey] as? Bool != true,
              let status = try? ClaudeUsageStatus.parsePayload(snapshot.rawJSON) else {
            return snapshot
        }
        let prior = previous.flatMap {
            $0.providerID == .claude ? try? ClaudeUsageStatus.parsePayload($0.rawJSON) : nil
        }
        func reconciled(_ window: RateLimitWindow?, prior: RateLimitWindow?) -> [String: Any]? {
            guard let window else { return nil }
            let sameWindow = prior.flatMap {
                abs($0.resetsAt.timeIntervalSince(window.resetsAt)) <= UsageFetcher.dedupTolerance ? $0 : nil
            }
            let floor = sameWindow.map {
                window.usedPercentage >= $0.usedPercentage ? $0.usedPercentage : 0
            } ?? 0
            return limitObject(
                used: max(floor, window.usedPercentage - 1),
                resetsAt: sameWindow?.resetsAt ?? window.resetsAt
            )
        }
        var limits: [String: Any] = [:]
        limits["five_hour"] = reconciled(status.fiveHour, prior: prior?.fiveHour)
        limits["seven_day"] = reconciled(status.sevenDay, prior: prior?.sevenDay)
        object["rate_limits"] = limits
        object[reconciledKey] = true
        guard let encoded = try? JSONSerialization.data(
                  withJSONObject: object,
                  options: [.sortedKeys, .withoutEscapingSlashes]
              ),
              case let rawJSON = String(decoding: encoded, as: UTF8.self),
              let adjusted = try? ClaudeUsageStatus.parsePayload(rawJSON) else {
            return snapshot
        }
        var result = snapshot
        result.rawJSON = rawJSON
        result.normalizedJSON = UsageNormalizer.encode(
            adjusted.normalizedUsage(providerID: .claude, capturedAt: snapshot.capturedAt)
        )
        return result
    }

    /// One `rate_limits` entry in the statusLine's shape (whole percentages
    /// as integers, the reset as Unix seconds).
    private static func limitObject(used: Double, resetsAt: Date) -> [String: Any] {
        [
            "used_percentage": used == used.rounded() ? Int(used) as Any : used as Any,
            "resets_at": Int(resetsAt.timeIntervalSince1970.rounded()),
        ]
    }

    /// Reads a complete probe transcript, replayed line by line so frames that
    /// a later redraw removes (the dialog closing) are still seen. The
    /// collector feeds a `ClaudeUsageScreenReader` read by read instead; this
    /// entry point serves tests and imports of logged transcripts.
    public static func parse(
        transcript: String,
        capturedAt: Date,
        rows: Int = ClaudeUsageCollector.terminalRows,
        columns: Int = ClaudeUsageCollector.terminalColumns
    ) -> ClaudeUsageScreen? {
        var reader = ClaudeUsageScreenReader(rows: rows, columns: columns)
        // Split on scalars: "\r\n" is a single Character, so a Character split
        // would never break a terminal line.
        let lines = transcript.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            let terminator = index < lines.count - 1 ? "\n" : ""
            reader.feed(String(Substring(line)) + terminator, capturedAt: capturedAt)
        }
        return reader.screen
    }

    /// The statusLine payload with `screen` merged in under `payloadKey`, or
    /// nil when the payload is not a JSON object.
    public static func merge(_ screen: ClaudeUsageScreen, intoPayload payload: String) -> String? {
        guard let payloadData = payload.data(using: .utf8),
              var object = (try? JSONSerialization.jsonObject(with: payloadData)) as? [String: Any],
              let screenData = try? JSONEncoder().encode(screen),
              let screenObject = try? JSONSerialization.jsonObject(with: screenData) else {
            return nil
        }
        object[payloadKey] = screenObject
        guard let merged = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.sortedKeys, .withoutEscapingSlashes]
        ) else {
            return nil
        }
        return String(decoding: merged, as: UTF8.self)
    }

    // MARK: - Screen text

    /// One section as rendered, after bars and whitespace are normalized:
    /// `Current week (Fable) 100% used Resets Dec 7 at 7pm (Europe/Berlin)`.
    /// A reset this pattern does not know (a new wording) skips the section
    /// rather than guessing.
    private static let sectionPattern = #"""
        Current (session|week)(?: \(([^()]+)\))?[^A-Za-z0-9]*?(\d{1,3}(?:\.\d+)?)% used Resets ((?:([A-Z][a-z]{2}) (\d{1,2}),? at )?(\d{1,2})(?::(\d{2}))? ?([AaPp][Mm])?) \(([A-Za-z_]+(?:/[A-Za-z0-9_+\-]+)*)\)
        """#

    private static let monthAbbreviations = [
        "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    ]

    /// How far in the past a dated reset may sit and still count as this
    /// window's (a cached frame shown just after the reset).
    private static let staleResetTolerance: TimeInterval = 24 * 60 * 60

    /// How far ahead a dated reset may sit: a week, plus a day for the
    /// screen's whole-hour rounding. A later date is an older stale frame,
    /// not next year's reset.
    private static let resetHorizon: TimeInterval = 8 * 24 * 60 * 60

    private static let sectionRegex = try? NSRegularExpression(pattern: sectionPattern)

    /// Every complete section in a rendered screen, in screen order.
    static func sections(inScreenText text: String, capturedAt: Date) -> [ClaudeUsageScreenSection] {
        guard text.contains("Current "), let regex = sectionRegex else { return [] }
        let normalized = compacted(text)
        let range = NSRange(normalized.startIndex..., in: normalized)
        return regex.matches(in: normalized, range: range).compactMap { match in
            section(from: match, in: normalized, capturedAt: capturedAt)
        }
    }

    /// Drops the usage bars (block elements U+2580 to U+259F) and folds every
    /// run of whitespace, line breaks included, into one space.
    private static func compacted(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in text.unicodeScalars {
            if (0x2580...0x259F).contains(scalar.value) || scalar.properties.isWhitespace {
                pendingSpace = !result.isEmpty
                continue
            }
            if pendingSpace {
                result.append(" ")
                pendingSpace = false
            }
            result.append(scalar)
        }
        return String(result)
    }

    private static func section(
        from match: NSTextCheckingResult,
        in text: String,
        capturedAt: Date
    ) -> ClaudeUsageScreenSection? {
        func group(_ index: Int) -> String? {
            Range(match.range(at: index), in: text).map { String(text[$0]) }
        }
        guard let periodText = group(1),
              let period = ClaudeUsageScreenSection.Period(rawValue: periodText),
              let usedPercentage = group(3).flatMap(Double.init),
              let resetText = group(4),
              let hour = group(7).flatMap(Int.init),
              let timeZoneIdentifier = group(10),
              let timeZone = TimeZone(identifier: timeZoneIdentifier) else {
            return nil
        }
        let minute = group(8).flatMap(Int.init) ?? 0
        var month: Int?
        if let monthText = group(5) {
            guard let index = monthAbbreviations.firstIndex(of: monthText) else { return nil }
            month = index + 1
        }
        guard let hour24 = hour24(hour, meridiem: group(9)),
              (0...59).contains(minute),
              let resetsAt = resolveReset(
                  month: month,
                  day: group(6).flatMap(Int.init),
                  hour: hour24,
                  minute: minute,
                  timeZone: timeZone,
                  capturedAt: capturedAt
              ) else {
            return nil
        }
        return ClaudeUsageScreenSection(
            period: period,
            scope: group(2)?.trimmingCharacters(in: .whitespaces),
            usedPercentage: usedPercentage,
            resetsAt: resetsAt,
            resetsText: "\(resetText) (\(timeZoneIdentifier))"
        )
    }

    private static func hour24(_ hour: Int, meridiem: String?) -> Int? {
        guard let meridiem = meridiem?.lowercased() else {
            return (0...23).contains(hour) ? hour : nil
        }
        guard (1...12).contains(hour) else { return nil }
        if meridiem == "am" { return hour == 12 ? 0 : hour }
        return hour == 12 ? 12 : hour + 12
    }

    /// Turns the shown wall-clock reset into a date. The screen omits the
    /// year, and omits the date entirely when the reset falls today.
    static func resolveReset(
        month: Int?,
        day: Int?,
        hour: Int,
        minute: Int,
        timeZone: TimeZone,
        capturedAt: Date
    ) -> Date? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let month, let day else {
            // Today at that time, or tomorrow once it has passed.
            guard let today = calendar.date(
                bySettingHour: hour,
                minute: minute,
                second: 0,
                of: capturedAt
            ) else {
                return nil
            }
            return today < capturedAt.addingTimeInterval(-60)
                ? calendar.date(byAdding: .day, value: 1, to: today)
                : today
        }
        // The first year that puts the reset at or after the capture (less a
        // stale-frame allowance); this also crosses New Year.
        let captureYear = calendar.component(.year, from: capturedAt)
        for year in (captureYear - 1)...(captureYear + 1) {
            let components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)
            guard let date = calendar.date(from: components),
                  calendar.component(.month, from: date) == month,
                  calendar.component(.day, from: date) == day else {
                continue
            }
            if date >= capturedAt.addingTimeInterval(-staleResetTolerance) {
                return date <= capturedAt.addingTimeInterval(resetHorizon) ? date : nil
            }
        }
        return nil
    }
}

/// One limit on the `/usage` screen, such as "Current week (Fable)".
public struct ClaudeUsageScreenSection: Codable, Sendable, Hashable {
    public enum Period: String, Codable, Sendable, Hashable {
        case session
        case week
    }

    public var period: Period
    /// Label in parentheses after the period, such as "all models" or
    /// "Fable"; nil when the screen shows none ("Current session").
    public var scope: String?
    public var usedPercentage: Double
    /// The screen shows minutes only, and may round, so this can sit a
    /// minute away from the statusLine reset of the same window.
    public var resetsAt: Date
    /// The reset as shown, such as "Dec 7 at 7pm (Europe/Berlin)".
    public var resetsText: String

    public init(
        period: Period,
        scope: String?,
        usedPercentage: Double,
        resetsAt: Date,
        resetsText: String
    ) {
        self.period = period
        self.scope = scope
        self.usedPercentage = usedPercentage
        self.resetsAt = resetsAt
        self.resetsText = resetsText
    }

    public var window: RateLimitWindow {
        RateLimitWindow(usedPercentage: usedPercentage, resetsAt: resetsAt)
    }

    enum CodingKeys: String, CodingKey {
        case period
        case scope
        case usedPercentage = "used_percentage"
        case resetsAt = "resets_at"
        case resetsText = "resets_text"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        period = try container.decode(Period.self, forKey: .period)
        scope = try container.decodeIfPresent(String.self, forKey: .scope)
        usedPercentage = try container.decode(Double.self, forKey: .usedPercentage)
        resetsAt = Date(timeIntervalSince1970: try container.decode(Double.self, forKey: .resetsAt))
        resetsText = try container.decode(String.self, forKey: .resetsText)
    }

    /// `resets_at` is stored as unix seconds, like statusLine's `rate_limits`.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(period, forKey: .period)
        try container.encodeIfPresent(scope, forKey: .scope)
        try container.encode(usedPercentage, forKey: .usedPercentage)
        try container.encode(Int(resetsAt.timeIntervalSince1970.rounded()), forKey: .resetsAt)
        try container.encode(resetsText, forKey: .resetsText)
    }
}

/// Feeds a probe's PTY output into a `TerminalScreen` and keeps the newest
/// complete reading of each `/usage` section, keyed by period and scope.
///
/// The screen first shows cached values while it shows "Refreshing usage…",
/// then patches the cells that changed. Later frames therefore win. A section
/// keeps its last reading when it scrolls away or the dialog closes. Frames
/// caught halfway through a patch fail the strict pattern (for example the
/// time zone reads "Europe/Be/Berlin") and leave the previous reading alone.
struct ClaudeUsageScreenReader: Sendable {
    private var terminal: TerminalScreen
    private var sections: [ClaudeUsageScreenSection] = []
    /// `terminal.generation` when the screen was last read; a feed that only
    /// moved the cursor changes nothing worth re-reading.
    private var readGeneration: Int?
    /// The latest frame showed at least one section, and the refresh
    /// indicator the dialog opens with has come and gone. The indicator sits
    /// below the sections and frames are drawn top-down, so requiring it
    /// first keeps a partly received frame from counting as settled.
    private(set) var isSettled = false
    private var sawRefreshIndicator = false
    /// The reading as of the first settled frame: fresh values, never the
    /// cached ones the dialog opens with. Later frames (the dialog closing)
    /// cannot replace it.
    private(set) var settledScreen: ClaudeUsageScreen?
    /// Some frame showed Claude's input prompt glyph: startup is over and
    /// typed keys reach the prompt.
    private(set) var hasShownPrompt = false
    static let promptGlyph = "\u{276F}"

    init(rows: Int, columns: Int) {
        terminal = TerminalScreen(rows: rows, columns: columns)
    }

    var screen: ClaudeUsageScreen? {
        sections.isEmpty ? nil : ClaudeUsageScreen(sections: sections)
    }

    mutating func feed(_ text: String, capturedAt: Date) {
        guard !text.isEmpty else { return }
        terminal.feed(text)
        guard terminal.generation != readGeneration else { return }
        readGeneration = terminal.generation
        let visible = terminal.render()
        if !hasShownPrompt {
            hasShownPrompt = visible.contains(Self.promptGlyph)
        }
        let parsed = ClaudeUsageScreen.sections(inScreenText: visible, capturedAt: capturedAt)
        for section in parsed {
            if let index = sections.firstIndex(where: {
                $0.period == section.period && $0.scope == section.scope
            }) {
                sections[index] = section
            } else {
                sections.append(section)
            }
        }
        let refreshing = visible.contains("Refreshing usage")
        sawRefreshIndicator = sawRefreshIndicator || refreshing
        isSettled = !parsed.isEmpty && sawRefreshIndicator && !refreshing
        if isSettled, settledScreen == nil {
            settledScreen = screen
        }
    }
}
