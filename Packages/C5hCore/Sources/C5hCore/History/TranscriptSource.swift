import Foundation

private typealias Object = [String: Any]

public struct TranscriptSource: HistorySource {
    public let profile: AgentProfile
    public init(_ profile: AgentProfile) { self.profile = profile }
    public var capabilities: Set<HistoryCapability> {
        var result: Set<HistoryCapability> = [.archive, .live, .identity, .quota, .tokens, .conversations, .execution]
        if profile.agent == .codex { result.insert(.accountSummary) }
        return result
    }

    public func files(policy: CollectionPolicy) throws -> [URL] {
        let home = URL(fileURLWithPath: profile.root)
        let fm = FileManager.default
        var sources = profile.agent == .claude ? ["projects"] : ["sessions", "archived_sessions"]
        if profile.agent == .claude && policy.categories.contains(.checkpoint) { sources.append("file-history") }
        if profile.agent == .claude && policy.categories.contains(.artifact) { sources.append("tasks") }
        var result = [URL]()
        for name in sources {
            let path = home.appendingPathComponent(name)
            guard path.resolvingSymlinksInPath().path == path.path,
                let walk = fm.enumerator(
                    at: path, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles])
            else { continue }
            for case let file as URL in walk {
                if policy.excludes(file.path) {
                    walk.skipDescendants()
                    continue
                }
                guard let flags = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                    flags.isSymbolicLink != true, flags.isRegularFile == true
                else { continue }
                if name == "projects" && file.pathComponents.contains("tool-results") {
                    if policy.categories.contains(.result) { result.append(file) }
                } else if name == "file-history" || (name == "tasks" && file.pathExtension == "json")
                    || file.pathExtension == "jsonl"
                {
                    result.append(file)
                }
            }
        }
        let history = home.appendingPathComponent("history.jsonl")
        if policy.categories.contains(.prompt), !policy.excludes(history.path),
            history.resolvingSymlinksInPath().path == history.path, fm.fileExists(atPath: history.path)
        {
            result.append(history)
        }
        return result
    }

    public func decode(_ line: Data, state: inout TranscriptState, policy: CollectionPolicy) throws -> [HistoryEvent] {
        guard let row = try JSONSerialization.jsonObject(with: line) as? Object else { return [] }
        let codex = profile.agent == .codex
        let outer = row["type"] as? String ?? ""
        let item = (codex ? row["payload"] : row["message"]) as? Object ?? row
        let kind = item["type"] as? String ?? outer
        let time =
            (row["timestamp"] as? String).flatMap {
                DateTimeService.parseUTC($0) ?? (try? Date($0, strategy: .iso8601))
            }
            ?? (row["ts"] as? Double).map { Date(timeIntervalSince1970: $0) }
            ?? (row["timestamp"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        guard let time = time ?? state.timestamp else { return [] }
        state.timestamp = time
        if outer.isEmpty {
            state.project = nil
            state.excluded = false
            state.model = nil
        }
        if let session = row["sessionId"] as? String ?? row["session_id"] as? String
            ?? (outer == "session_meta" ? item["id"] as? String : nil)
        {
            state.session = session
        }
        if row["isSidechain"] as? Bool == true { state.subagent = true }
        if let agent = row["agentId"] as? String, !state.session.hasSuffix("/" + agent) {
            state.parent = state.session
            state.session += "/" + agent
            state.subagent = true
        }
        if let parent = item["forked_from_id"] as? String { state.parent = parent }
        if let source = item["source"] as? Object, let sub = source["subagent"] as? Object,
            let spawn = sub["thread_spawn"] as? Object
        {
            state.parent = spawn["parent_thread_id"] as? String
            state.subagent = true
        }
        if let cwd = row["cwd"] as? String ?? item["cwd"] as? String ?? row["project"] as? String {
            state.project = cwd
            state.excluded = policy.excludes(cwd) || cwd == ClaudeUsageCollector.probeWorkingDirectory().path
        }
        if let model = item["model"] as? String { state.model = model }
        let session = state.session
        let model = state.model
        guard !state.excluded, !state.subagent || policy.categories.contains(.subagent),
            time >= policy.from, policy.days <= 0 || time >= Date().addingTimeInterval(-Double(policy.days) * 86400)
        else { return [] }
        var events = [HistoryEvent]()
        var ordinal = 0
        let seed = historyDigest(profile.agent.rawValue + "|" + String(decoding: line, as: UTF8.self))
        func emit(
            _ category: HistoryCategory, _ value: Any? = nil, key: String? = nil, tool: String? = nil,
            usage: TokenBreakdown? = nil, context: Int? = nil, duration: Double? = nil,
            amount: Double? = nil, status: String? = nil
        ) {
            ordinal += 1
            guard policy.categories.contains(category) else { return }
            let unique = key ?? "\(seed):\(ordinal)"
            let id = historyDigest("\(profile.agent.rawValue):\(category.rawValue):\(unique)")
            var event = HistoryEvent(id: id, session: session, time: time, category: category)
            event.model = model
            event.tool = tool
            event.usage = usage
            event.duration = duration
            event.amount = amount
            event.context = context
            event.status = status
            if let tool, tool.hasPrefix("mcp") || tool == "Skill" { event.tags.insert(.extensions) }
            if let tool, ["Agent", "Task", "spawn_agent"].contains(tool) { event.tags.insert(.subagent) }
            if let text = value as? String {
                event.body = Data(text.utf8)
            } else if let value {
                event.body = try? JSONSerialization.data(
                    withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed])
            }
            events.append(event)
        }
        if outer == "session_meta" || outer == "turn_context" || row["cwd"] != nil || row["customTitle"] != nil {
            var fields = Object()
            for field in [
                "cwd", "gitBranch", "version", "cli_version", "originator", "model_provider",
                "effort", "uuid", "parentUuid", "turn_id", "agentId", "customTitle", "slug",
            ] {
                fields[field] = row[field] ?? item[field]
            }
            if !policy.categories.contains(.prompt) || !policy.categories.contains(.response) {
                fields.removeValue(forKey: "customTitle")
            }
            if let git = item["git"] as? Object {
                fields["branch"] = git["branch"]
                fields["commit"] = git["commit_hash"]
            }
            emit(.metadata, fields)
        }
        if outer.isEmpty, !policy.exclusions.isEmpty && row["project"] == nil { return [] }
        if outer.isEmpty, let text = row["display"] as? String ?? row["text"] as? String {
            emit(.prompt, text, key: "history:\(session):\(time.timeIntervalSince1970):\(text)")
            return events
        }
        if let usage = item["usage"] as? Object, !codex, let message = item["id"] as? String {
            let input = usage["input_tokens"] as? Int
            let output = usage["output_tokens"] as? Int
            let read = usage["cache_read_input_tokens"] as? Int
            let write = usage["cache_creation_input_tokens"] as? Int
            let counts = [input, output, read, write].compactMap { $0 }
            if !counts.isEmpty {
                emit(
                    .tokens, key: message,
                    usage: TokenBreakdown(
                        input: input, output: output,
                        cacheRead: read, cacheWrite: write, reasoning: nil, total: counts.reduce(0, +)))
            }
        }
        if kind == "token_count" {
            if let limits = item["rate_limits"] as? Object { emit(.limits, limits) }
            if let info = item["info"] as? Object {
                if let size = info["model_context_window"] as? Int { emit(.context, context: size) }
                if let total = info["total_token_usage"] as? Object, let count = total["total_tokens"] as? Int {
                    let old = state.previous
                    let current = TokenBreakdown(
                        input: total["input_tokens"] as? Int, output: total["output_tokens"] as? Int,
                        cacheRead: total["cached_input_tokens"] as? Int,
                        cacheWrite: total["cache_write_input_tokens"] as? Int,
                        reasoning: total["reasoning_output_tokens"] as? Int, total: count)
                    state.previous = current
                    let previous = old?.total ?? 0
                    if count > previous {
                        func delta(_ x: Int?, _ y: Int?) -> Int? { x.map { max(0, $0 - (y ?? 0)) } }
                        var usage = TokenBreakdown(
                            input: delta(current.input, old?.input), output: delta(current.output, old?.output),
                            cacheRead: delta(current.cacheRead, old?.cacheRead),
                            cacheWrite: delta(current.cacheWrite, old?.cacheWrite),
                            reasoning: delta(current.reasoning, old?.reasoning), total: count - previous)
                        if old == nil, let last = info["last_token_usage"] as? Object,
                            let n = last["total_tokens"] as? Int, n < count
                        {
                            usage = TokenBreakdown(
                                input: last["input_tokens"] as? Int, output: last["output_tokens"] as? Int,
                                cacheRead: last["cached_input_tokens"] as? Int,
                                cacheWrite: last["cache_write_input_tokens"] as? Int,
                                reasoning: last["reasoning_output_tokens"] as? Int, total: n)
                        }
                        emit(.tokens, key: "\(time.timeIntervalSince1970):\(count):\(model ?? "")", usage: usage)
                    }
                }
            }
        }
        if let files = item["changes"] as? Object, ["patch_apply_end", "patch_apply_begin"].contains(kind) {
            emit(.patch, files, key: item["call_id"] as? String, tool: "apply_patch", status: kind)
        }
        if ["permission_request", "permission_response", "exec_approval_request", "apply_patch_approval_request"]
            .contains(kind)
        {
            emit(.tool, item.filter { ["call_id", "type", "decision", "approval_id"].contains($0.key) }, status: kind)
        }
        if let cost = row["costUSD"] as? Double ?? item["cost_usd"] as? Double { emit(.cost, amount: cost) }
        if let ms = row["durationMs"] as? Double ?? item["duration_ms"] as? Double {
            emit(.performance, duration: ms / 1000, status: kind)
        } else if ["error", "turn_aborted", "task_complete", "task_started", "retry"].contains(kind) {
            emit(.performance, status: kind)
        }
        if outer == "compacted" || kind == "context_compacted" || row["subtype"] as? String == "compact_boundary" {
            emit(.context, status: "Compaction")
        }
        let role = item["role"] as? String ?? outer
        if let text = item["content"] as? String, ["user", "assistant"].contains(role) {
            emit(role == "user" ? .prompt : .response, text)
        }
        let blocks = item["content"] as? [Object] ?? [item]
        for (index, block) in blocks.enumerated() {
            let type = block["type"] as? String ?? ""
            let call = block["call_id"] as? String ?? block["id"] as? String ?? block["tool_use_id"] as? String
            switch type {
            case "text", "input_text", "output_text":
                if ["user", "assistant"].contains(role), let text = block["text"] as? String {
                    let key = (row["uuid"] as? String).map { "\($0):\(index)" }
                    emit(role == "user" ? .prompt : .response, text, key: key)
                }
            case "tool_use", "function_call", "custom_tool_call", "web_search_call":
                let name = block["name"] as? String ?? type
                let ext = name.hasPrefix("mcp") || name == "Skill"
                let delegate = ["Agent", "Task", "spawn_agent"].contains(name)
                if let call, ext { state.extensions.insert(call) }
                if let call, delegate { state.delegates.insert(call) }
                if (ext && !policy.categories.contains(.extensions))
                    || (delegate && !policy.categories.contains(.subagent))
                {
                    if let call { state.blockedCalls.insert(call) }
                    continue
                }
                let edit = ["Edit", "Write", "MultiEdit", "apply_patch", "NotebookEdit"].contains(name)
                if edit && !policy.categories.contains(.patch) {
                    if let call { state.blockedCalls.insert(call) }
                    continue
                }
                if policy.categories.contains(.tool) { emit(edit ? .patch : .tool, block, key: call, tool: name) }
            case "tool_result", "function_call_output", "custom_tool_call_output":
                if let call, state.blockedCalls.remove(call) != nil { continue }
                if !policy.categories.contains(.extensions) && (block["name"] as? String)?.hasPrefix("mcp") == true {
                    continue
                }
                if !policy.categories.contains(.attachment), let content = block["content"] as? [Object],
                    content.contains(where: { ["image", "document"].contains($0["type"] as? String ?? "") })
                {
                    continue
                }
                guard policy.categories.contains(.result) else { continue }
                emit(.result, block, key: call, status: block["is_error"] as? Bool == true ? "Failed" : nil)
                if let call, state.extensions.remove(call) != nil { events[events.count - 1].tags.insert(.extensions) }
                if let call, state.delegates.remove(call) != nil { events[events.count - 1].tags.insert(.subagent) }
            case "image", "document", "input_image", "input_file": emit(.attachment, block)
            case "reasoning":
                if let summary = block["summary"] as? [Object], !summary.isEmpty { emit(.response, summary) }
            default: break
            }
        }
        return events
    }
}
