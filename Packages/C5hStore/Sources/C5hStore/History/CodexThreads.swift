import C5hCore
import Foundation
import GRDB

private struct ThreadPage: Decodable {
    struct Entry: Decodable {
        let id: String
        let updatedAt: Int?
        let cwd: String?
    }
    let data: [Entry]
    let nextCursor: String?
}

extension HistoryStore {
    /// Local rollout files are preferred. Read server-only threads without resuming them.
    public func backfillThreads(_ p: AgentProfile) async throws -> Int {
        let policy = try await policy(p.id)
        guard p.agent == .codex, policy.enabled, policy.scan, p.monitored else { return 0 }
        try await scan(p)
        let client = CodexAppServerClient(executableURL: try await cli(.codex), environment: p.environment)
        var count = 0
        for archived in [false, true] {
            var cursor: String?
            var visited = Set<String>()
            repeat {
                try Task.checkCancellation()
                var params: [String: Any] = [
                    "archived": archived, "limit": 100,
                    "sourceKinds": [
                        "cli", "vscode", "exec", "appServer", "subAgent", "subAgentReview",
                        "subAgentCompact", "subAgentThreadSpawn", "subAgentOther", "unknown",
                    ],
                ]
                params["cursor"] = cursor
                let raw = try await client.read(.threads, parameters: JSONSerialization.data(withJSONObject: params))
                let page = try JSONDecoder().decode(ThreadPage.self, from: Data(raw.utf8))
                for entry in page.data {
                    try Task.checkCancellation()
                    let sid = historyDigest("codex/" + entry.id)
                    let source = historyDigest("thread/read/" + entry.id)
                    let last = try await database.writer.read { db in
                        try Double.fetchOne(
                            db,
                            sql: """
                                SELECT max(CASE WHEN source=? THEN observed ELSE 1e15 END)
                                FROM activity_events WHERE session=?
                                """, arguments: [source, sid])
                    }
                    if let last, last >= Double(entry.updatedAt ?? 0) { continue }
                    guard !policy.excludes(entry.cwd ?? ""), entry.cwd != nil || policy.exclusions.isEmpty else {
                        continue
                    }
                    let options: [String: Any] = ["threadId": entry.id, "includeTurns": true]
                    let result = try await client.read(
                        .thread, parameters: JSONSerialization.data(withJSONObject: options))
                    try await archiveThread(Data(result.utf8), profile: p, policy: policy, source: source)
                    count += 1
                }
                cursor = page.nextCursor
                if let cursor, !visited.insert(cursor).inserted { throw ArchiveError.invalid }
            } while cursor != nil
        }
        return count
    }

    func archiveThread(_ data: Data, profile p: AgentProfile, policy: CollectionPolicy, source: String) async throws {
        typealias Object = [String: Any]
        guard let raw = try JSONSerialization.jsonObject(with: data) as? Object,
            let thread = raw["thread"] as? Object, let id = thread["id"] as? String,
            let created = thread["createdAt"] as? Double
        else { throw ArchiveError.invalid }
        var state = TranscriptState(session: id)
        state.project = thread["cwd"] as? String
        state.parent = thread["forkedFromId"] as? String
        if let source = thread["source"] as? Object, source["subAgent"] != nil { state.subagent = true }
        guard !policy.excludes(state.project ?? ""), state.project != nil || policy.exclusions.isEmpty,
            !state.subagent || policy.categories.contains(.subagent)
        else { return }
        var events = [HistoryEvent]()
        for turn in thread["turns"] as? [Object] ?? [] {
            let time = Date(timeIntervalSince1970: turn["startedAt"] as? Double ?? created)
            guard time >= policy.from else { continue }
            for item in turn["items"] as? [Object] ?? [] {
                guard let itemID = item["id"] as? String, let kind = item["type"] as? String else { continue }
                func append(_ category: HistoryCategory, _ value: Any?) throws {
                    guard policy.categories.contains(category), let value else { return }
                    let bytes = try JSONSerialization.data(
                        withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed])
                    var record = HistoryEvent(
                        id: historyDigest("thread/\(id)/\(itemID)/\(category.rawValue)"),
                        session: id, time: time, category: category, body: bytes)
                    record.status = item["status"] as? String
                    if category == .tool { record.tool = item["tool"] as? String ?? kind }
                    events.append(record)
                }
                switch kind {
                case "userMessage":
                    let blocks = item["content"] as? [Object] ?? []
                    try append(.prompt, blocks.compactMap { $0["text"] as? String })
                    let files = blocks.filter { ["image", "localImage"].contains($0["type"] as? String ?? "") }
                    if !files.isEmpty { try append(.attachment, files) }
                case "agentMessage": try append(.response, item["text"])
                case "commandExecution":
                    try append(.tool, item["command"])
                    try append(.result, item["aggregatedOutput"])
                case "mcpToolCall" where policy.categories.contains(.extensions):
                    try append(.tool, item["arguments"])
                    try append(.result, item["result"])
                case "fileChange": try append(.patch, item["changes"])
                case "contextCompaction": try append(.context, kind)
                default: break
                }
            }
        }
        guard !events.isEmpty else { return }
        try await commit(
            events.map { ($0, state) }, sourceID: source, profile: p, cursor: Cursor(state: state),
            policy: policy, archive: archive(), fileBacked: false)
    }
}
