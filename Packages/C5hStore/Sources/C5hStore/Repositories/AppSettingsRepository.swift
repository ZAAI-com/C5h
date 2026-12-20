import Foundation
import GRDB
import C5hCore

public protocol AppSettingsRepository: Sendable {
    func get<T: Decodable & Sendable>(_ key: String, as type: T.Type) async throws -> T?
    func set<T: Encodable & Sendable>(_ key: String, value: T) async throws
    func remove(_ key: String) async throws
}

public struct GRDBAppSettingsRepository: AppSettingsRepository {
    let writer: any DatabaseWriter

    public init(database: Database) {
        self.writer = database.writer
    }

    public func get<T: Decodable & Sendable>(_ key: String, as type: T.Type) async throws -> T? {
        let record = try await writer.read { db in
            try AppSettingRecord.fetchOne(db, key: key)
        }
        guard let json = record?.valueJson, let data = json.data(using: .utf8) else {
            return nil
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    public func set<T: Encodable & Sendable>(_ key: String, value: T) async throws {
        let data = try JSONEncoder().encode(value)
        guard let json = String(data: data, encoding: .utf8) else {
            throw C5hError.databaseError("AppSettingsRepository: failed to encode \(key) value as UTF-8")
        }
        let record = AppSettingRecord(
            key: key,
            valueJson: json,
            updatedAt: DateTimeService.formatUTC(.now)
        )
        try await writer.write { db in
            try record.upsert(db)
        }
    }

    public func remove(_ key: String) async throws {
        try await writer.write { db in
            _ = try AppSettingRecord.deleteOne(db, key: key)
        }
    }
}

public extension AppSettingsRepository {
    /// Preserve the original live quota monitor until collection preferences are configured.
    func permitsQuota(_ provider: ProviderID, profileID: String? = nil) async -> Bool {
        guard let settings = self as? GRDBAppSettingsRepository else { return true }
        let id = profileID ?? provider.rawValue
        do {
            return try await settings.writer.read { db in
                if try Bool.fetchOne(db, sql: "SELECT monitored FROM connections WHERE id=?", arguments: [id]) == false {
                    return false
                }
                guard try Int.fetchOne(db, sql: "SELECT 1 FROM collection_settings WHERE scope IN ('*',?) LIMIT 1", arguments: [id]) != nil else { return true }
                let policy = try HistoryStore.policy(id, db: db)
                return policy.enabled && policy.live && policy.categories.contains(.limits)
            }
        } catch { return false }
    }
}
