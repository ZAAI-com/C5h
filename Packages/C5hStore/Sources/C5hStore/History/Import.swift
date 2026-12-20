import C5hCore
import Darwin
import Foundation
import GRDB

public struct HistoryPreview: Sendable {
    public let files: Int
    public let bytes: Int
}

struct Cursor: Sendable {
    var position = 0
    var state: TranscriptState
    var signature = ""
    var modified = 0.0
}

extension HistoryStore {
    public func preview(_ p: AgentProfile) async throws -> HistoryPreview {
        let files = try TranscriptSource(p).files(policy: await policy(p.id))
        return HistoryPreview(
            files: files.count,
            bytes: files.reduce(0) {
                $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            })
    }

    public func scan(_ p: AgentProfile, live: Bool = false, changed: [URL]? = nil, full: Bool = false) async throws {
        let settings = try await policy(p.id)
        guard settings.enabled, p.monitored, live ? settings.live : settings.scan else { return }
        guard FileManager.default.fileExists(atPath: p.root) else { throw ArchiveError.missing }
        let source = TranscriptSource(p)
        let archive = try archive()
        let lock = Darwin.open(directory.appendingPathComponent("scan.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw ArchiveError.busy }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw ArchiveError.busy }
        let files = try changed ?? source.files(policy: settings)
        var skipped = 0
        var seen = Set<String>()
        for file in files {
            let file = file.standardizedFileURL
            try Task.checkCancellation()
            guard file.path.hasPrefix(p.root + "/"), file.resolvingSymlinksInPath().path == file.path,
                !settings.excludes(file.path)
            else { continue }
            let relative = String(file.path.dropFirst(p.root.count + 1))
            let name = file.lastPathComponent.lowercased()
            guard !["auth.json", "credentials.json", "config.json", "settings.json", "secrets.json"].contains(name),
                !name.hasPrefix(".env"), !name.hasSuffix(".pem"), !name.hasSuffix(".key")
            else { continue }
            let id = historyDigest(p.id + "/" + relative)
            seen.insert(id)
            do {
                skipped += try await importFile(
                    file, id: id, relative: relative, source: source,
                    policy: settings, archive: archive, full: full)
            } catch let error as ArchiveError { throw error } catch is CancellationError {
                throw CancellationError()
            } catch let error as DatabaseError { throw error } catch { skipped += 1 }
        }
        let transcriptRoot = URL(fileURLWithPath: p.root).appendingPathComponent(
            p.agent == .claude ? "projects" : "sessions")
        let canReconcile = FileManager.default.isReadableFile(atPath: transcriptRoot.path)
        let failures = skipped
        let paths = seen
        try await database.writer.write { db in
            guard try Self.policy(p.id, db: db) == settings else { throw ArchiveError.changed }
            if changed == nil {
                if !settings.preserve && failures == 0 && canReconcile {
                    // A settings change invalidates checkpoints. An invalidated
                    // file omitted by a filter is not evidence of deletion.
                    let restricted =
                        !settings.exclusions.isEmpty
                        || !settings.categories.isSuperset(of: [.checkpoint, .prompt, .result, .artifact])
                    let old = try String.fetchAll(
                        db, sql: "SELECT source FROM import_checkpoints WHERE profile=? AND (modified<>-1 OR ?=0)",
                        arguments: [p.id, restricted])
                    for path in old where !paths.contains(path) {
                        try db.execute(sql: "DELETE FROM source_events WHERE source=?", arguments: [path])
                        try db.execute(sql: "DELETE FROM import_checkpoints WHERE source=?", arguments: [path])
                    }
                    try db.execute(
                        sql:
                            "DELETE FROM activity_events WHERE session IN (SELECT id FROM sessions WHERE profile=?) AND NOT EXISTS(SELECT 1 FROM source_events WHERE event=activity_events.id)",
                        arguments: [p.id])
                }
                if settings.days > 0 {
                    try db.execute(
                        sql: """
                            DELETE FROM activity_events WHERE time < ? AND session IN (SELECT id FROM sessions WHERE profile=?)
                            """, arguments: [Date().timeIntervalSince1970 - Double(settings.days) * 86400, p.id])
                }
                if !settings.preserve || settings.days > 0 { try Self.clean(db) }
                try db.execute(
                    sql: """
                        INSERT INTO source_coverage(profile,scanned,files,skipped,warning) VALUES(?,?,?,?,NULL)
                        ON CONFLICT(profile) DO UPDATE SET scanned=excluded.scanned, files=excluded.files,
                        skipped=excluded.skipped, warning=NULL
                        """, arguments: [p.id, Date().timeIntervalSince1970, files.count, failures])
            }
        }
        if changed == nil && (!settings.preserve || settings.days > 0 || full) { try await collectFiles(archive) }
    }

    private func importFile(
        _ file: URL, id: String, relative: String, source: TranscriptSource,
        policy: CollectionPolicy, archive: LocalArchive, full: Bool
    ) async throws -> Int {
        let profile = source.profile
        let attrs = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
        guard attrs.isRegularFile == true, let size = attrs.fileSize, let date = attrs.contentModificationDate else {
            return 1
        }
        let modified = date.timeIntervalSince1970
        var cursor = try await database.writer.read { db -> Cursor in
            guard
                let row = try Row.fetchOne(db, sql: "SELECT * FROM import_checkpoints WHERE source=?", arguments: [id])
            else {
                return Cursor(state: .init(session: id))
            }
            return Cursor(
                position: row["length"],
                state: try JSONDecoder().decode(
                    TranscriptState.self,
                    from: archive.open(row["state"])), signature: row["signature"], modified: row["modified"])
        }
        if cursor.modified == -1 { cursor = Cursor(state: .init(session: id)) }
        if !full && cursor.modified == modified && size == cursor.position { return 0 }
        let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ArchiveError.missing }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        func signature(_ end: Int) throws -> String {
            try handle.seek(toOffset: UInt64(max(0, end - 1024)))
            return archive.name(try handle.read(upToCount: min(1024, end)) ?? Data())
        }
        if cursor.position > 0 {
            let tail = try signature(min(size, cursor.position))
            if size < cursor.position || tail != cursor.signature
                || (size == cursor.position && modified != cursor.modified)
            {
                cursor = Cursor(state: .init(session: id))
            }
        }
        cursor.state.original = policy.categories.contains(.metadata) ? file.path : nil
        var skipped = 0
        if relative.hasPrefix("file-history/") || relative.hasPrefix("tasks/") || relative.contains("/tool-results/") {
            guard date >= policy.from, policy.exclusions.isEmpty, size <= 128 * 1024 * 1024,
                policy.categories.contains(.subagent)
            else { return 1 }
            let category: HistoryCategory =
                relative.hasPrefix("file-history/") ? .checkpoint : (relative.hasPrefix("tasks/") ? .artifact : .result)
            guard policy.categories.contains(category) else { return 0 }
            let parent = file.deletingLastPathComponent()
            cursor.state.session =
                category == .result ? parent.deletingLastPathComponent().lastPathComponent : parent.lastPathComponent
            try handle.seek(toOffset: 0)
            let data = try handle.readToEnd() ?? Data()
            let event = HistoryEvent(
                id: historyDigest(id + archive.name(data)), session: cursor.state.session,
                time: date, category: category, body: data)
            cursor.position = size
            cursor.modified = modified
            cursor.signature = try signature(size)
            try await commit(
                [(event, cursor.state)], sourceID: id, profile: profile, cursor: cursor, policy: policy,
                archive: archive)
            return 0
        }
        try handle.seek(toOffset: UInt64(cursor.position))
        var buffer = Data()
        var batch = [(HistoryEvent, TranscriptState)]()
        var bytes = 0
        var read = cursor.position
        while read < size {
            try Task.checkCancellation()
            guard let data = try handle.read(upToCount: min(size - read, 256 * 1024)), !data.isEmpty else { break }
            read += data.count
            buffer.append(data)
            while let end = buffer.firstIndex(of: 10) {
                let line = Data(buffer[..<end])
                buffer.removeSubrange(...end)
                cursor.position += line.count + 1
                bytes += line.count
                if !line.isEmpty {
                    do {
                        let events = try source.decode(line, state: &cursor.state, policy: policy)
                        for event in events { batch.append((event, cursor.state)) }
                    } catch { skipped += 1 }
                }
                if batch.count >= 512 || bytes >= 4 * 1024 * 1024 {
                    cursor.signature = try signature(cursor.position)
                    try handle.seek(toOffset: UInt64(read))
                    try await commit(
                        batch, sourceID: id, profile: profile, cursor: cursor, policy: policy, archive: archive)
                    batch.removeAll(keepingCapacity: true)
                    bytes = 0
                }
            }
            guard buffer.count < 128 * 1024 * 1024 else { return skipped + 1 }
        }
        // A writer may have flushed part of its last JSON object. Retry that line on the next pass.
        if !buffer.isEmpty, let events = try? source.decode(buffer, state: &cursor.state, policy: policy) {
            for event in events { batch.append((event, cursor.state)) }
            cursor.position += buffer.count
        }
        cursor.modified = modified
        cursor.signature = try signature(cursor.position)
        try await commit(batch, sourceID: id, profile: profile, cursor: cursor, policy: policy, archive: archive)
        return skipped
    }

    func commit(
        _ events: [(HistoryEvent, TranscriptState)], sourceID: String, profile: AgentProfile,
        cursor: Cursor, policy: CollectionPolicy, archive: LocalArchive, fileBacked: Bool = true
    ) async throws {
        let now = Date().timeIntervalSince1970
        var savedState = cursor.state
        if !policy.categories.contains(.metadata) { savedState.project = nil }
        if !policy.categories.contains(.tokens) { savedState.previous = nil }
        let state = try archive.seal(JSONEncoder().encode(savedState))
        try await database.writer.write { db in
            guard try Self.policy(profile.id, db: db) == policy,
                try Bool.fetchOne(db, sql: "SELECT monitored FROM connections WHERE id=?", arguments: [profile.id])
                    == true
            else { throw ArchiveError.changed }
            let sessionSQL = try db.makeStatement(
                sql: """
                    INSERT INTO sessions(id,profile,agent,parent,project,started,ended) VALUES(?,?,?,?,?,?,?)
                    ON CONFLICT(id) DO UPDATE SET started=min(started,excluded.started), ended=max(ended,excluded.ended),
                        project=coalesce(excluded.project,project), parent=coalesce(excluded.parent,parent)
                    """)
            let eventSQL = try db.makeStatement(
                sql: """
                    INSERT OR IGNORE INTO activity_events VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                    """)
            let link = try db.makeStatement(sql: "INSERT OR IGNORE INTO source_events VALUES(?,?)")
            let seen = try db.makeStatement(
                sql: """
                    SELECT CASE WHEN EXISTS(SELECT 1 FROM history_exclusions WHERE id=?) THEN -1 ELSE EXISTS(SELECT 1 FROM activity_events WHERE id=?) END
                    """)
            for (event, context) in events {
                if policy.days > 0 && event.time.timeIntervalSince1970 < now - Double(policy.days) * 86400 { continue }
                let existing = try Int.fetchOne(seen, arguments: [event.id, event.id])
                if existing == -1 { continue }
                if existing == 1 {
                    try link.execute(arguments: [sourceID, event.id])
                    continue
                }
                let session = historyDigest(profile.agent.rawValue + "/" + event.session)
                let parent = context.parent.map { historyDigest(profile.agent.rawValue + "/" + $0) }
                let project = policy.categories.contains(.metadata) ? context.project : nil
                let t = event.time.timeIntervalSince1970
                try sessionSQL.execute(arguments: [session, profile.id, profile.agent.rawValue, parent, project, t, t])
                let content = try event.body.map { try archive.put($0, db: db) }
                let usage = event.usage
                try eventSQL.execute(arguments: [
                    event.id, session, event.category.rawValue, t, now, sourceID,
                    event.model, event.tool, content, usage?.input, usage?.output, usage?.cacheRead, usage?.cacheWrite,
                    usage?.reasoning, usage?.total, event.duration, event.context, event.amount, event.status,
                ])
                try link.execute(arguments: [sourceID, event.id])
                var tags = event.tags
                if context.subagent { tags.insert(.subagent) }
                if event.category == .patch { tags.insert(.tool) }
                for tag in tags {
                    try db.execute(
                        sql: "INSERT OR IGNORE INTO event_tags VALUES(?,?)", arguments: [event.id, tag.rawValue])
                }
            }
            try db.execute(
                sql: """
                    UPDATE sessions SET attribution='Verified',account=(SELECT account FROM verified_sessions WHERE session=sessions.id)
                    WHERE id IN (SELECT session FROM verified_sessions WHERE profile=?) AND attribution='Unassigned'
                    """, arguments: [profile.id])
            if policy.limitMB > 0 {
                let global = try Self.policy("*", db: db).limitMB
                if global > 0, let size = try Int.fetchOne(db, sql: "SELECT SUM(bytes) FROM archive_content"),
                    size > global * 1_048_576
                {
                    throw ArchiveError.capacity
                }
                if global == 0 || policy.limitMB < global {
                    let size =
                        try Int.fetchOne(
                            db,
                            sql: """
                                SELECT SUM(bytes) FROM archive_content WHERE id IN (
                                    SELECT e.content FROM sessions s JOIN activity_events e ON s.id=e.session
                                    WHERE s.profile=? AND e.content IS NOT NULL)
                                """, arguments: [profile.id]) ?? 0
                    if size > policy.limitMB * 1_048_576 { throw ArchiveError.capacity }
                }
            }
            guard fileBacked else { return }
            try db.execute(
                sql: "INSERT OR REPLACE INTO import_checkpoints VALUES(?,?,?,?,?,?)",
                arguments: [sourceID, profile.id, cursor.position, cursor.modified, cursor.signature, state])
        }
    }

    static func clean(_ db: GRDB.Database) throws {
        try db.execute(
            sql: """
                DELETE FROM sessions WHERE NOT EXISTS(SELECT 1 FROM activity_events WHERE session=sessions.id);
                DELETE FROM archive_content WHERE NOT EXISTS(SELECT 1 FROM activity_events WHERE content=archive_content.id);
                """)
    }

    func collectFiles(_ archive: LocalArchive) async throws {
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        try await database.writer.write { db in
            for name in files where name.count == 64 && name.allSatisfy(\.isHexDigit) {
                if try Int.fetchOne(db, sql: "SELECT 1 FROM archive_content WHERE id=?", arguments: [name]) == nil {
                    try FileManager.default.removeItem(at: archive.path(name))
                }
            }
        }
    }
}
