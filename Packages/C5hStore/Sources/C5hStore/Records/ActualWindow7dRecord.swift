import Foundation
import GRDB
import C5hCore

struct ActualWindow7dRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "actual_windows_7d"

    var id: String
    var providerId: String
    var startAt: String
    var durationSeconds: Int
    var timeZoneId: String
    var usedPercentage: Double
    var source: String
    var confidence: String
    var usageSnapshotId: String?
    var accountKey: String?
    var createdAt: String
    var updatedAt: String

    enum CodingKeys: String, CodingKey {
        case id
        case providerId = "provider_id"
        case startAt = "start_at"
        case durationSeconds = "duration_seconds"
        case timeZoneId = "time_zone_id"
        case usedPercentage = "used_percentage"
        case source
        case confidence
        case usageSnapshotId = "usage_snapshot_id"
        case accountKey = "account_key"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    /// Encodes `account_key` only when set. Migrations before v6 run against a
    /// schema without that column but still write through this record (v3
    /// converts legacy rows), so an untagged write must not name it. Omitting
    /// nil also means an untagged update never clears an existing tag.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(providerId, forKey: .providerId)
        try container.encode(startAt, forKey: .startAt)
        try container.encode(durationSeconds, forKey: .durationSeconds)
        try container.encode(timeZoneId, forKey: .timeZoneId)
        try container.encode(usedPercentage, forKey: .usedPercentage)
        try container.encode(source, forKey: .source)
        try container.encode(confidence, forKey: .confidence)
        try container.encodeIfPresent(usageSnapshotId, forKey: .usageSnapshotId)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        // Not encodeIfPresent: GRDB's container records an explicit NULL
        // for nil, which would still name the column.
        if let accountKey {
            try container.encode(accountKey, forKey: .accountKey)
        }
    }

    init(from window: ActualWindow7d) {
        self.id = window.id.uuidString
        self.providerId = window.providerID.rawValue
        self.startAt = DateTimeService.formatUTC(window.startAt)
        self.durationSeconds = window.durationSeconds
        self.timeZoneId = window.timeZoneIdentifier
        self.usedPercentage = window.usedPercentage
        self.source = window.source.rawValue
        self.confidence = window.confidence.rawValue
        self.usageSnapshotId = window.usageSnapshotID?.uuidString
        self.accountKey = window.accountKey
        self.createdAt = DateTimeService.formatUTC(window.createdAt)
        self.updatedAt = DateTimeService.formatUTC(window.updatedAt)
    }

    func toActualWindow7d() throws -> ActualWindow7d {
        guard
            let uuid = UUID(uuidString: id),
            let pid = ProviderID(rawValue: providerId),
            let start = DateTimeService.parseUTC(startAt),
            let src = ActualWindowSource(rawValue: source),
            let conf = WindowConfidence(rawValue: confidence)
        else {
            throw C5hError.databaseError("Invalid ActualWindow7dRecord: \(id)")
        }
        return ActualWindow7d(
            id: uuid,
            providerID: pid,
            startAt: start,
            durationSeconds: durationSeconds,
            timeZoneIdentifier: timeZoneId,
            usedPercentage: usedPercentage,
            source: src,
            confidence: conf,
            usageSnapshotID: usageSnapshotId.flatMap { UUID(uuidString: $0) },
            accountKey: accountKey,
            createdAt: DateTimeService.parseUTC(createdAt) ?? start,
            updatedAt: DateTimeService.parseUTC(updatedAt) ?? .distantPast
        )
    }
}
