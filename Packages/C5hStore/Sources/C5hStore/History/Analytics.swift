import C5hCore
import Foundation
import GRDB

public enum MetricGroup: String, CaseIterable, Sendable {
    case overview = "Overview"
    case account = "Accounts"
    case model = "Models"
    case project = "Projects"
    case agent = "Agents"
    case tool = "Tools"
    case activity = "Activity"
    case performance = "Performance"
    case context = "Context"

    var expression: String {
        switch self {
        case .overview: "'All activity'"
        case .account:
            """
            coalesce((SELECT agent || ' · ' || label || ' (' || substr(account,1,8) || ')'
                FROM connections WHERE account=s.account ORDER BY rowid LIMIT 1),'Unassigned')
            """
        case .model: "coalesce(e.model,'Unknown model')"
        case .project: "coalesce(s.project,'Unknown project')"
        case .agent: "s.agent"
        case .tool: "e.tool"
        case .activity: "date(e.time,'unixepoch','localtime')"
        case .performance: "coalesce(e.status,e.tool)"
        case .context: "e.model"
        }
    }
}

public struct MetricRow: Identifiable, Sendable {
    public let id: String
    public let sessions, events, days, errors: Int
    public let input, output, cached, writes, reasoning, tokens, context: Int?
    public let duration, cost: Double?
    init(_ r: Row) {
        id = r["name"]
        sessions = r["sessions"]
        events = r["events"]
        days = r["days"]
        errors = r["errors"] ?? 0
        input = r["input"]
        output = r["output"]
        cached = r["cached"]
        writes = r["writes"]
        reasoning = r["reasoning"]
        tokens = r["tokens"]
        context = r["context"]
        duration = r["duration"]
        cost = r["cost"]
    }
}

public enum ChargeType: String, CaseIterable, Sendable {
    case monthly = "Monthly"
    case yearly = "Annual"
    case usage = "Additional usage"
    case credit = "Credit purchase"
    case discount = "Discount"
}
public struct Charge: Identifiable, Sendable {
    public var id = UUID().uuidString
    public var account = ""
    public var kind = ChargeType.monthly
    public var amount = 0.0
    public var currency = "USD"
    public var start = Date()
    public var end: Date?
    public init() {}

    public func expense(in interval: DateInterval, calendar: Calendar = .current) -> Double {
        var date = start
        var n = 0
        var sum = 0.0
        let until = min(interval.end, end ?? .distantFuture)
        while date < until {
            if date >= interval.start { sum += kind == .discount ? -amount : amount }
            guard kind == .monthly || kind == .yearly else { break }
            n += 1
            guard let next = calendar.date(byAdding: kind == .monthly ? .month : .year, value: n, to: start),
                next > date
            else { break }
            date = next
        }
        return sum
    }
}

public struct Price: Sendable {
    public var model = ""
    public var start = Date()
    public var currency = "USD"
    public var input = 0.0, output = 0.0, cacheRead = 0.0, cacheWrite = 0.0
    public init() {}
}

extension HistoryStore {
    public func metrics(_ filter: HistoryFilter, group: MetricGroup) async throws -> [MetricRow] {
        try await database.writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT \(group.expression) name,count(DISTINCT s.id) sessions,count(*) events,
                        count(DISTINCT date(e.time,'unixepoch','localtime')) days,
                        sum(e.status IN ('error','Failed','turn_aborted')) errors,sum(e.input) input,sum(e.output) output,
                        sum(e.cacheRead) cached,sum(e.cacheWrite) writes,sum(e.reasoning) reasoning,sum(e.total) tokens,
                        max(e.context) context,avg(e.duration) duration,sum(e.amount) cost
                    FROM sessions s JOIN activity_events e ON s.id=e.session
                    WHERE \(filter.clause) AND (\(group.expression)) IS NOT NULL
                    GROUP BY \(group == .account ? "s.account" : "1")
                    ORDER BY \(group == .activity ? "name DESC" : "tokens DESC, events DESC")
                    """, arguments: filter.args
            ).map(MetricRow.init)
        }
    }

    public func save(_ charge: Charge) async throws {
        guard charge.amount.isFinite, charge.amount >= 0, (charge.end ?? .distantFuture) > charge.start,
            !charge.account.isEmpty, charge.currency.count == 3
        else { throw ArchiveError.invalid }
        try await database.writer.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO cost_records VALUES(?,?,?,?,?,?,?)",
                arguments: [
                    charge.id, charge.account, charge.kind.rawValue, charge.amount,
                    charge.currency.uppercased(), charge.start.timeIntervalSince1970, charge.end?.timeIntervalSince1970,
                ])
        }
    }

    public func removeCharge(_ id: String) async throws {
        try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM cost_records WHERE id=?", arguments: [id])
        }
    }

    public func charges(account: String = "") async throws -> [Charge] {
        try await database.writer.read { db in
            try Row.fetchAll(
                db, sql: "SELECT * FROM cost_records WHERE ?='' OR account=? ORDER BY start DESC",
                arguments: [account, account]
            ).map { r in
                var c = Charge()
                c.id = r["id"]
                c.account = r["account"]
                c.amount = r["amount"]
                c.kind = ChargeType(rawValue: r["kind"]) ?? .usage
                c.currency = r["currency"]
                c.start = Date(timeIntervalSince1970: r["start"])
                c.end = (r["end"] as Double?).map { Date(timeIntervalSince1970: $0) }
                return c
            }
        }
    }

    public func save(_ price: Price) async throws {
        guard !price.model.isEmpty, price.currency.count == 3,
            [price.input, price.output, price.cacheRead, price.cacheWrite].allSatisfy({ $0.isFinite && $0 >= 0 })
        else { throw ArchiveError.invalid }
        try await database.writer.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO model_pricing VALUES(?,?,?,?,?,?,?)",
                arguments: [
                    price.model, price.start.timeIntervalSince1970, price.currency.uppercased(),
                    price.input, price.output, price.cacheRead, price.cacheWrite,
                ])
        }
    }

    public func estimates(_ filter: HistoryFilter) async throws -> [String: Double] {
        try await database.writer.read { db in
            // Cached input is included in Codex input. Claude reports separate buckets.
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT p.currency,sum((max(0,e.input-CASE WHEN s.agent='codex' THEN coalesce(e.cacheRead,0) ELSE 0 END)*p.input
                        +e.output*p.output+coalesce(e.cacheRead,0)*p.cacheRead+coalesce(e.cacheWrite,0)*p.cacheWrite)/1000000.0) value
                    FROM activity_events e JOIN sessions s ON s.id=e.session JOIN model_pricing p ON p.model=e.model
                    AND p.start=(SELECT max(start) FROM model_pricing WHERE model=e.model AND start<=e.time)
                    WHERE \(filter.clause) AND e.input IS NOT NULL AND e.output IS NOT NULL GROUP BY p.currency
                    """, arguments: filter.args)
            return Dictionary(uniqueKeysWithValues: rows.map { ($0["currency"] as String, $0["value"] as Double) })
        }
    }
}
