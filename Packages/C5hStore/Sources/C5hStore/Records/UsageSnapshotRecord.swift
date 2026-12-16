import Foundation
import GRDB
import C5hCore

struct UsageSnapshotRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "usage_snapshots"

    var id: String
    var providerId: String
    var capturedAt: String
    var rawJson: String
    var normalizedJson: String
    var accountKey: String?

    enum CodingKeys: String, CodingKey {
        case id
        case providerId = "provider_id"
        case capturedAt = "captured_at"
        case rawJson = "raw_json"
        case normalizedJson = "normalized_json"
        case accountKey = "account_key"
    }

    /// Encodes `account_key` only when set. Migrations before v6 run against a
    /// schema without that column but still write through this record (v3
    /// converts legacy rows), so an untagged write must not name it. Omitting
    /// nil also means an untagged update never clears an existing tag.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(providerId, forKey: .providerId)
        try container.encode(capturedAt, forKey: .capturedAt)
        try container.encode(rawJson, forKey: .rawJson)
        try container.encode(normalizedJson, forKey: .normalizedJson)
        // Not encodeIfPresent: GRDB's container records an explicit NULL
        // for nil, which would still name the column.
        if let accountKey {
            try container.encode(accountKey, forKey: .accountKey)
        }
    }

    init(from snapshot: UsageSnapshot) {
        self.id = snapshot.id.uuidString
        self.providerId = snapshot.providerID.rawValue
        self.capturedAt = DateTimeService.formatUTC(snapshot.capturedAt)
        self.rawJson = snapshot.rawJSON
        self.normalizedJson = snapshot.normalizedJSON
        self.accountKey = snapshot.accountKey
    }

    func toUsageSnapshot() throws -> UsageSnapshot {
        guard
            let uuid = UUID(uuidString: id),
            let pid = ProviderID(rawValue: providerId),
            let captured = DateTimeService.parseUTC(capturedAt)
        else {
            throw C5hError.databaseError("Invalid UsageSnapshotRecord: \(id)")
        }
        return UsageSnapshot(
            id: uuid,
            providerID: pid,
            capturedAt: captured,
            rawJSON: rawJson,
            normalizedJSON: normalizedJson,
            accountKey: accountKey
        )
    }
}
