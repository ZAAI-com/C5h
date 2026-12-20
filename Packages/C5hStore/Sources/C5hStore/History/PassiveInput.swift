import C5hCore
import Foundation

extension HistoryStore {
    /// Accept status line and hook JSON only from a deliberately configured local command.
    /// The normal transcript importer remains authoritative for messages and tokens.
    public func captureClaude(_ data: Data, profileID: String, now: Date = .now) async throws {
        guard let p = try await profiles().first(where: { $0.id == profileID && $0.agent == .claude && $0.monitored })
        else { return }
        let policy = try await policy(p.id)
        guard policy.enabled, policy.live, policy.passiveClaude else { return }
        typealias Object = [String: Any]
        guard let json = try JSONSerialization.jsonObject(with: data) as? Object,
            let id = json["session_id"] as? String, !id.isEmpty
        else { throw ArchiveError.invalid }
        if let location = json["transcript_path"] as? String {
            let path = URL(fileURLWithPath: location).resolvingSymlinksInPath().path
            guard path.hasPrefix(p.root + "/projects/"), !policy.excludes(path) else { return }
        }
        let cwd = json["cwd"] as? String ?? (json["workspace"] as? Object)?["current_dir"] as? String
        guard !policy.excludes(cwd ?? ""), cwd != nil || policy.exclusions.isEmpty else { return }
        if json["agent_id"] != nil && !policy.categories.contains(.subagent) { return }
        var state = TranscriptState(session: id)
        state.project = cwd
        state.model = (json["model"] as? Object)?["id"] as? String
        state.timestamp = now
        let key = historyDigest("passive/" + p.id + "/" + id)
        var events = [HistoryEvent]()
        func append(
            _ category: HistoryCategory, _ value: Object, status: String? = nil, tool: String? = nil,
            duration: Double? = nil, context: Int? = nil
        ) throws {
            guard policy.categories.contains(category), !value.isEmpty else { return }
            let body = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
            var event = HistoryEvent(
                id: historyDigest(key + category.rawValue + String(decoding: body, as: UTF8.self)),
                session: id, time: now, category: category, body: body)
            event.model = state.model
            event.tool = tool
            event.status = status
            event.duration = duration
            event.context = context
            events.append(event)
        }
        if let limits = json["rate_limits"] as? Object { try append(.limits, limits) }
        if let context = json["context_window"] as? Object {
            try append(.context, context, context: context["context_window_size"] as? Int)
        }
        if let cost = json["cost"] as? Object {
            // Keep cumulative readings independent from charge and per-call sums.
            try append(.cost, cost.filter { $0.key == "total_cost_usd" }, status: "Session estimate")
            try append(.performance, cost.filter { $0.key.contains("duration") || $0.key.contains("lines_") })
        }
        if let event = json["hook_event_name"] as? String {
            let name = json["tool_name"] as? String
            if (name?.hasPrefix("mcp") == true || name == "Skill") && !policy.categories.contains(.extensions) {
                return
            }
            let meta = json.filter {
                [
                    "hook_event_name", "tool_name", "tool_use_id", "permission_mode",
                    "duration_ms", "agent_type", "agent_id", "reason", "source",
                ].contains($0.key)
            }
            let ms = json["duration_ms"] as? Double
            try append(.performance, meta, status: event, tool: name, duration: ms.map { $0 / 1000 })
            if event == "PermissionRequest" {
                try append(.tool, meta, status: event, tool: name)
            }
        }
        guard !events.isEmpty else { return }
        let vault = try archive()
        try await commit(
            events.map { ($0, state) }, sourceID: key, profile: p, cursor: Cursor(state: state),
            policy: policy, archive: vault, fileBacked: false)
    }
}
