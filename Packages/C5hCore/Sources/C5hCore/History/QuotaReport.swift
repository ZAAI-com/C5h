import Foundation

public struct QuotaReport: Sendable {
    public struct Bucket: Sendable, Identifiable {
        public let id: String
        public let detail: String
    }
    public let windows, hits: Int
    public let unused: Double?
    public let projection: Date?
    public let buckets: [Bucket]

    public init(points: [UsagePoint], latest: UsageSnapshot?, now: Date = .now) {
        let groups = Dictionary(
            grouping: points.filter { $0.fiveHourResetsAt != nil && $0.hasActiveFiveHourWindow },
            by: \.fiveHourResetsAt)
        let peaks = groups.compactMap { $0.value.compactMap(\.fiveHour).max() }
        windows = peaks.count
        hits = peaks.filter { $0 >= 100 }.count
        let expired = groups.compactMap { key, values -> Double? in
            guard let end = key, end <= now, let point = values.last, end.timeIntervalSince(point.capturedAt) <= 900,
                let used = point.fiveHour
            else { return nil }
            return max(0, 100 - used)
        }
        unused = expired.isEmpty ? nil : expired.reduce(0, +) / Double(expired.count)
        var forecast: Date?
        if let latest = points.last, let end = latest.fiveHourResetsAt, let pct = latest.fiveHour,
            pct < 100, end > now, now.timeIntervalSince(latest.capturedAt) < 1800,
            let first = groups[end]?.first, let initial = first.fiveHour, initial < pct
        {
            let elapsed = latest.capturedAt.timeIntervalSince(first.capturedAt)
            let limit = latest.capturedAt.addingTimeInterval((100 - pct) * elapsed / (pct - initial))
            if elapsed >= 300 && limit < end && limit > now { forecast = limit }
        }
        projection = forecast
        var rows = [Bucket]()
        if let latest, let fields = try? JSONSerialization.jsonObject(with: Data(latest.rawJSON.utf8)) as? [String: Any]
        {
            var groups = fields["rateLimitsByLimitId"] as? [String: Any] ?? [:]
            if groups.isEmpty { groups["Codex"] = fields["rateLimits"] }
            for (name, value) in groups {
                guard let group = value as? [String: Any] else { continue }
                if let credits = group["credits"] as? [String: Any], let balance = credits["balance"] {
                    if !(balance is NSNull) {
                        rows.append(Bucket(id: name + " credits", detail: String(describing: balance)))
                    }
                }
                for slot in ["primary", "secondary"] {
                    guard let info = group[slot] as? [String: Any], let used = info["usedPercent"] as? Double else {
                        continue
                    }
                    let minutes = (info["windowDurationMins"] as? Int).map { " · \($0) min" } ?? ""
                    rows.append(Bucket(id: name + " " + slot, detail: used.formatted() + "%" + minutes))
                }
            }
            if let limits = fields["rate_limits"] as? [String: Any] {
                for (id, value) in limits where !["five_hour", "seven_day"].contains(id) {
                    if let bucket = value as? [String: Any], let used = bucket["used_percentage"] as? Double {
                        rows.append(Bucket(id: id, detail: used.formatted() + "%"))
                    }
                }
            }
        }
        for (model, pct) in points.last?.modelSevenDay ?? [:] {
            rows.append(Bucket(id: model + " weekly", detail: pct.formatted() + "%"))
        }
        buckets = rows.sorted { $0.id < $1.id }
    }
}
