import C5hCore
import CryptoKit
import Foundation
import GRDB

public struct HistoryFilter: Sendable, Hashable {
    public var profile = ""
    public var session = ""
    public var project = ""
    public var model = ""
    public var tool = ""
    public var category = ""
    public var owner = ""
    public var start = Date.distantPast
    public var end = Date.distantFuture
    public init() {}

    var clause: String {
        var predicates = ["e.time>=?", "e.time<?"]
        for (field, value) in fields where !value.isEmpty {
            if field == "e.category" {
                predicates.append("(e.category=? OR EXISTS(SELECT 1 FROM event_tags WHERE event=e.id AND category=?))")
                continue
            }
            predicates.append(field == "s.project" ? "instr(lower(s.project),lower(?))>0" : field + "=?")
        }
        return predicates.joined(separator: " AND ")
    }
    private var fields: [(String, String)] {
        [
            ("s.profile", profile), ("s.id", session), ("s.project", project), ("e.model", model), ("e.tool", tool),
            ("e.category", category), ("coalesce(s.account,'unassigned')", owner),
        ]
    }
    var args: StatementArguments {
        var params: StatementArguments = [start.timeIntervalSince1970, end.timeIntervalSince1970]
        for (field, value) in fields where !value.isEmpty {
            params += [value]
            if field == "e.category" { params += [value] }
        }
        return params
    }
}

public struct HistorySession: Identifiable, Hashable, Sendable {
    public let id, agent, profile, attribution: String
    public let project, model, parent, account: String?
    public let started, ended: Date
    public let count: Int
    public let tokens: Int?
    public let cost: Double?
    init(_ r: Row) {
        id = r["id"]
        agent = r["agent"]
        profile = r["profile"]
        attribution = r["attribution"]
        project = r["project"]
        model = r["model"]
        parent = r["parent"]
        account = r["account"]
        started = Date(timeIntervalSince1970: r["started"])
        ended = Date(timeIntervalSince1970: r["ended"])
        count = r["events"]
        tokens = r["tokens"]
        cost = r["cost"]
    }
}

public struct HistoryItem: Identifiable, Sendable, Codable {
    public let id, session, category, agent, profile, attribution: String
    public let account, project, parent: String?
    public let time, observed: Date
    public let tool, model, status, text, base64: String?
    public let total, input, output, cacheRead, cacheWrite, reasoning, context: Int?
    public let amount, duration: Double?
    init(_ r: Row, archive: LocalArchive) throws {
        id = r["id"]
        session = r["session"]
        agent = r["agent"]
        profile = r["profile"]
        account = r["account"]
        project = r["project"]
        parent = r["parent"]
        attribution = r["attribution"]
        category = r["category"]
        tool = r["tool"]
        model = r["model"]
        status = r["status"]
        time = Date(timeIntervalSince1970: r["time"])
        observed = Date(timeIntervalSince1970: r["observed"])
        total = r["total"]
        input = r["input"]
        output = r["output"]
        cacheRead = r["cacheRead"]
        cacheWrite = r["cacheWrite"]
        reasoning = r["reasoning"]
        amount = r["amount"]
        duration = r["duration"]
        context = r["context"]
        let data = try (r["content"] as String?).map { try archive.read(id: $0, inline: r["payload"]) }
        let embedded = category == HistoryCategory.attachment.rawValue ? Self.attachment(data) : nil
        text = embedded == nil ? data.flatMap { String(data: $0, encoding: .utf8) } : nil
        base64 = embedded ?? (text == nil ? data?.base64EncodedString() : nil)
    }

    private static func attachment(_ data: Data?) -> String? {
        guard let data, let block = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let source = block["source"] as? [String: Any], source["type"] as? String == "base64" {
            return source["data"] as? String
        }
        if let uri = block["image_url"] as? String ?? block["file_data"] as? String,
            uri.hasPrefix("data:"), let range = uri.range(of: ";base64,")
        {
            return String(uri[range.upperBound...])
        }
        return nil
    }
}

public struct Coverage: Sendable {
    public var files = 0, skipped = 0, unassigned = 0, sessions = 0
    public var first, last, scanned, refreshed, summarized: Date?
    public var warning, pollError: String?
    public var bytes = [String: Int]()
    public init() {}
}

extension HistoryStore {
    public func original(_ session: String) async throws -> URL? {
        let vault = try archive()
        return try await database.writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT i.state FROM activity_events e JOIN source_events se ON se.event=e.id
                    JOIN import_checkpoints i ON i.source=se.source WHERE e.session=?
                    """, arguments: [session])
            for row in rows {
                let state = try JSONDecoder().decode(TranscriptState.self, from: vault.open(row["state"]))
                if let path = state.original, FileManager.default.fileExists(atPath: path) {
                    return URL(fileURLWithPath: path)
                }
            }
            return nil
        }
    }

    public func plans(_ account: String) async throws -> [String] {
        try await database.writer.read { db in
            try Row.fetchAll(
                db, sql: "SELECT time, plan FROM account_plan_history WHERE account=? ORDER BY time DESC",
                arguments: [account]
            ).map { row in
                Date(timeIntervalSince1970: row["time"]).formatted(date: .abbreviated, time: .omitted) + " · "
                    + (row["plan"] as String)
            }
        }
    }

    public func coverage(_ profile: String) async throws -> Coverage {
        try await database.writer.read { db in
            var info = Coverage()
            func date(_ row: Row, _ name: String) -> Date? {
                (row[name] as Double?).map { Date(timeIntervalSince1970: $0) }
            }
            if let row = try Row.fetchOne(
                db, sql: "SELECT * FROM source_coverage WHERE profile=?", arguments: [profile])
            {
                info.files = row["files"] ?? 0
                info.skipped = row["skipped"] ?? 0
                info.scanned = date(row, "scanned")
                info.refreshed = date(row, "refreshed")
                info.summarized = date(row, "summarized")
                info.warning = row["warning"]
                info.pollError = row["pollError"]
            }
            if let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT min(started) first,max(ended) last,count(*) n,sum(account IS NULL) missing
                    FROM sessions WHERE profile=?
                    """, arguments: [profile])
            {
                info.first = date(row, "first")
                info.last = date(row, "last")
                info.sessions = row["n"]
                info.unassigned = row["missing"] ?? 0
            }
            for row in try Row.fetchAll(
                db,
                sql: """
                    SELECT category,sum(bytes) size FROM (
                    SELECT DISTINCT category,c.id,c.bytes FROM sessions s JOIN activity_events e ON s.id=e.session
                    JOIN archive_content c ON c.id=e.content WHERE s.profile=?) GROUP BY category
                    """, arguments: [profile])
            { info.bytes[row["category"]] = row["size"] }
            return info
        }
    }

    public func sessions(
        _ filter: HistoryFilter, search: String = "", limit: Int = 150,
        offset: Int = 0
    ) async throws -> [HistorySession] {
        let vault = search.isEmpty ? nil : try archive()
        return try await database.writer.read { db in
            // Page the indexed session list before aggregating content on the common path.
            if vault == nil && filter == HistoryFilter() {
                return try Row.fetchAll(
                    db,
                    sql: """
                        WITH recent AS MATERIALIZED (
                            SELECT * FROM sessions ORDER BY ended DESC,id LIMIT ? OFFSET ?
                        )
                        SELECT s.*,max(e.model) model,count(*) events,sum(total) tokens,sum(amount) cost
                        FROM recent s CROSS JOIN activity_events e ON s.id=e.session
                        GROUP BY s.id ORDER BY s.ended DESC,s.id
                        """, arguments: [limit, offset]
                ).map(HistorySession.init)
            }
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT s.*,max(e.model) model,count(*) events,sum(total) tokens,sum(amount) cost
                    FROM sessions s JOIN activity_events e ON s.id=e.session WHERE \(filter.clause)
                    GROUP BY s.id ORDER BY s.ended DESC,s.id
                    """, arguments: filter.args)
            var found = [HistorySession]()
            var skip = offset
            while let row = try rows.next() {
                try Task.checkCancellation()
                let session = HistorySession(row)
                if let vault, session.project?.localizedCaseInsensitiveContains(search) != true {
                    let contents = try Row.fetchCursor(
                        db,
                        sql: """
                            SELECT c.id,c.payload FROM activity_events e JOIN archive_content c ON e.content=c.id
                            WHERE e.session=?
                            """, arguments: [session.id])
                    var match = false
                    while let item = try contents.next() {
                        try Task.checkCancellation()
                        let content = try vault.read(id: item["id"], inline: item["payload"])
                        if String(data: content, encoding: .utf8)?.localizedCaseInsensitiveContains(search) == true {
                            match = true
                            break
                        }
                    }
                    if !match { continue }
                }
                if skip > 0 {
                    skip -= 1
                    continue
                }
                found.append(session)
                if found.count >= limit { break }
            }
            return found
        }
    }

    public func items(_ filter: HistoryFilter, limit: Int = 100, offset: Int = 0) async throws -> [HistoryItem] {
        let vault = try archive()
        return try await database.writer.read { db in
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT e.*,s.agent,s.profile,s.attribution,s.account,s.project,s.parent,c.payload FROM activity_events e JOIN sessions s ON s.id=e.session
                    LEFT JOIN archive_content c ON c.id=e.content WHERE \(filter.clause)
                    ORDER BY e.time,e.rowid LIMIT ? OFFSET ?
                    """, arguments: filter.args + [limit, offset])
            var items = [HistoryItem]()
            while let row = try rows.next() { items.append(try HistoryItem(row, archive: vault)) }
            return items
        }
    }

    public func assign(_ filter: HistoryFilter, to profile: AgentProfile) async throws {
        guard let account = profile.account else { throw ArchiveError.identity }
        try await database.writer.write { db in
            try db.execute(
                sql: """
                    UPDATE sessions SET account=?, attribution='Assigned' WHERE agent=? AND attribution<>'Verified'
                    AND id IN (SELECT s.id FROM sessions s JOIN activity_events e ON e.session=s.id WHERE \(filter.clause))
                    """, arguments: [account, profile.agent.rawValue] + filter.args)
        }
    }

    public func delete(_ filter: HistoryFilter) async throws {
        let vault = try archive()
        try await database.writer.write { db in
            try db.execute(
                sql: """
                    INSERT OR IGNORE INTO history_exclusions SELECT e.id FROM activity_events e
                    JOIN sessions s ON s.id=e.session WHERE \(filter.clause)
                    """, arguments: filter.args)
            if filter.category == HistoryCategory.metadata.rawValue {
                try db.execute(
                    sql: """
                        UPDATE sessions SET project=NULL WHERE id IN (
                        SELECT e.session FROM activity_events e JOIN sessions s ON s.id=e.session WHERE \(filter.clause))
                        """, arguments: filter.args)
            }
            try db.execute(sql: "DELETE FROM activity_events WHERE id IN (SELECT id FROM history_exclusions)")
            try db.execute(
                sql:
                    "DELETE FROM import_checkpoints WHERE NOT EXISTS(SELECT 1 FROM source_events WHERE source=import_checkpoints.source)"
            )
            try Self.clean(db)
            try db.execute(
                sql: """
                    UPDATE sessions SET started=(SELECT min(time) FROM activity_events WHERE session=sessions.id),
                    ended=(SELECT max(time) FROM activity_events WHERE session=sessions.id)
                    """)
        }
        try await collectFiles(vault)
    }

    public enum ExportFormat: String, CaseIterable, Sendable { case json, csv, encrypted }
    // The portable key is returned to the user separately. Never store it with the export.
    public func export(_ filter: HistoryFilter, to url: URL, format: ExportFormat) async throws -> String? {
        let vault = try archive()
        let key = SymmetricKey(size: .bits256)
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600])
        else { throw ArchiveError.invalid }
        defer { try? FileManager.default.removeItem(at: temp) }
        try await database.writer.read { db in
            let file = try FileHandle(forWritingTo: temp)
            defer { try? file.close() }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let header =
                format == .csv
                ? "Session,Agent,Profile,Account,Attribution,Project,Date,Category,Model,Tool,Tokens,Content\r\n" : "["
            try file.write(contentsOf: Data(header.utf8))
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT e.*,s.agent,s.profile,s.attribution,s.account,s.project,s.parent,c.payload FROM activity_events e JOIN sessions s ON s.id=e.session
                    LEFT JOIN archive_content c ON c.id=e.content WHERE \(filter.clause) ORDER BY e.time,e.rowid
                    """, arguments: filter.args)
            var first = true
            while let row = try rows.next() {
                try Task.checkCancellation()
                let event = try HistoryItem(row, archive: vault)
                if format == .csv {
                    let fields = [
                        event.session, event.agent, event.profile, event.account ?? "", event.attribution,
                        event.project ?? "", event.time.ISO8601Format(), event.category, event.model ?? "",
                        event.tool ?? "", event.total.map(String.init) ?? "", event.text ?? event.base64 ?? "",
                    ]
                    let line = fields.map { text -> String in
                        let prefix = text.first.map { "=+-@\t\r".contains($0) } == true ? "'" : ""
                        return "\"" + prefix + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                    }.joined(separator: ",")
                    try file.write(contentsOf: Data((line + "\r\n").utf8))
                } else {
                    if !first { try file.write(contentsOf: Data(",".utf8)) }
                    var data = try encoder.encode(event)
                    if format == .encrypted {
                        guard let combined = try AES.GCM.seal(data, using: key).combined else { throw ArchiveError.key }
                        data = try encoder.encode(combined)
                    }
                    try file.write(contentsOf: data)
                }
                first = false
            }
            if format != .csv { try file.write(contentsOf: Data("]".utf8)) }
            try file.synchronize()
        }
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: url)
        }
        return format == .encrypted ? key.withUnsafeBytes { Data($0).base64EncodedString() } : nil
    }
}
