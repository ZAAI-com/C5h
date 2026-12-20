import C5hCore
import Foundation
import Network

/// Optional OTLP/HTTP JSON receiver. Bind explicitly to IPv4 loopback, with one
/// request per connection. Never forward provider payloads to another endpoint.
final class LocalTelemetry: Sendable {
    private let listener: NWListener

    init(store: HistoryStore, paths: [String: String]) throws {
        let options = NWParameters.tcp
        options.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: 14318)
        listener = try NWListener(using: options)
        let queue = DispatchQueue(label: "C5h.OTLP")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 10) { connection.cancel() }
            Self.receive(connection, store: store, paths: paths, buffer: Data())
        }
        listener.stateUpdateHandler = { state in
            if case .failed = state {
                for profile in paths.values {
                    Task { await store.report(profile, error: ArchiveError.listener, polling: true) }
                }
            }
        }
        listener.start(queue: queue)
    }

    func stop() { listener.cancel() }

    private static func receive(_ connection: NWConnection, store: HistoryStore, paths: [String: String], buffer: Data)
    {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { bytes, _, done, error in
            guard let bytes, error == nil else {
                connection.cancel()
                return
            }
            var input = buffer
            input.append(bytes)
            guard input.count <= 8 * 1024 * 1024 else {
                reply(connection, false)
                return
            }
            guard let end = input.range(of: Data("\r\n\r\n".utf8)) else {
                if done || input.count > 8192 {
                    reply(connection, false)
                    return
                }
                receive(connection, store: store, paths: paths, buffer: input)
                return
            }
            let lines = String(decoding: input[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let request = lines[0].split(separator: " ")
            let lengths = lines.filter { $0.lowercased().hasPrefix("content-length:") }
            guard request.count == 3, request[0] == "POST", let profile = paths[String(request[1])],
                lengths.count == 1, let length = Int(lengths[0].dropFirst(15).trimmingCharacters(in: .whitespaces)),
                length >= 0, length <= 8 * 1024 * 1024,
                lines.contains(where: { $0.lowercased().hasPrefix("content-type: application/json") })
            else {
                reply(connection, false)
                return
            }
            let body = Data(input[end.upperBound...])
            if body.count < length && !done {
                receive(connection, store: store, paths: paths, buffer: input)
                return
            }
            guard body.count == length else {
                reply(connection, false)
                return
            }
            Task {
                do {
                    try await store.telemetry(body, profileID: profile)
                    reply(connection, true)
                } catch { reply(connection, false) }
            }
        }
    }

    private static func reply(_ connection: NWConnection, _ success: Bool) {
        let status = success ? "200 OK" : "400 Bad Request"
        let text =
            "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: 2\r\n\r\n{}"
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}

extension HistoryStore {
    /// Keep observations separate from transcript totals. Cumulative OTel counters
    /// and token_count events often describe exactly the same model request.
    func telemetry(_ data: Data, profileID: String) async throws {
        typealias Object = [String: Any]
        guard let p = try await profiles().first(where: { $0.id == profileID && $0.monitored && $0.agent == .claude })
        else { return }
        let policy = try await policy(p.id)
        guard policy.enabled, policy.live, policy.telemetryID != nil, policy.exclusions.isEmpty else { return }
        guard let payload = try JSONSerialization.jsonObject(with: data) as? Object else { throw ArchiveError.invalid }
        var entries = [(HistoryEvent, TranscriptState)]()
        func record(_ point: Object, metric: String?) throws {
            var fields = [String: String]()
            for field in point["attributes"] as? [Object] ?? [] {
                guard let name = field["key"] as? String,
                    [
                        "session.id", "event.name", "model", "tool_name", "duration_ms", "success", "type",
                        "input_tokens", "output_tokens", "cache_read_tokens", "cache_creation_tokens", "cost_usd",
                    ].contains(name),
                    let value = field["value"] as? Object,
                    let raw = value["stringValue"] ?? value["intValue"] ?? value["doubleValue"] ?? value["boolValue"]
                else { continue }
                fields[name] = String(describing: raw)
            }
            guard let session = fields["session.id"], !session.isEmpty,
                let nanos = point["timeUnixNano"].flatMap({ Double(String(describing: $0)) }), nanos.isFinite
            else { return }
            let name = metric ?? fields["event.name"] ?? ""
            let category: HistoryCategory
            switch name {
            case "claude_code.token.usage": category = .tokens
            case "claude_code.cost.usage": category = .cost
            case "claude_code.lines_of_code.count": category = .patch
            case "claude_code.tool_result", "tool_result", "claude_code.api_request", "api_request",
                "claude_code.api_error", "api_error", "claude_code.active_time.total":
                category = .performance
            default: return
            }
            guard policy.categories.contains(category) else { return }
            if !policy.categories.contains(.tokens) { fields = fields.filter { !$0.key.contains("tokens") } }
            if !policy.categories.contains(.cost) { fields["cost_usd"] = nil }
            if !policy.categories.contains(.tool) { fields["tool_name"] = nil }
            if let value = point["asInt"] ?? point["asDouble"] { fields["value"] = String(describing: value) }
            let body = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
            let time = Date(timeIntervalSince1970: nanos / 1e9)
            var event = HistoryEvent(
                id: historyDigest("\(name)/\(nanos)/\(body.base64EncodedString())"),
                session: session, time: time, category: category, body: body)
            event.model = fields["model"]
            event.status = "OTLP · " + name
            if policy.categories.contains(.performance) {
                event.duration = fields["duration_ms"].flatMap(Double.init).map { $0 / 1000 }
            }
            entries.append((event, TranscriptState(session: session)))
        }
        for group in payload["resourceLogs"] as? [Object] ?? [] {
            for scope in group["scopeLogs"] as? [Object] ?? [] {
                for item in scope["logRecords"] as? [Object] ?? [] { try record(item, metric: nil) }
            }
        }
        for group in payload["resourceMetrics"] as? [Object] ?? [] {
            for scope in group["scopeMetrics"] as? [Object] ?? [] {
                for metric in scope["metrics"] as? [Object] ?? [] {
                    guard let aggregate = metric["sum"] as? Object ?? metric["gauge"] as? Object else { continue }
                    for item in aggregate["dataPoints"] as? [Object] ?? [] {
                        try record(item, metric: metric["name"] as? String)
                    }
                }
            }
        }
        guard let first = entries.first else { return }
        try await commit(
            entries, sourceID: historyDigest("otel/" + p.id), profile: p, cursor: Cursor(state: first.1),
            policy: policy, archive: archive(), fileBacked: false)
    }
}
