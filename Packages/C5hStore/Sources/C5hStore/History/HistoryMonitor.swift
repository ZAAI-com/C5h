import C5hCore
import CoreServices
import Foundation
import GRDB

// FSEvents can coalesce or drop events. Incremental reconciliation is the source of truth.
private final class FileChanges: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "C5h.HistoryChanges")
    private var paths = Set<String>()
    private var stream: FSEventStreamRef?

    init(roots: [String]) {
        guard !roots.isEmpty else { return }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil)
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
        stream = FSEventStreamCreate(
            nil,
            { _, info, _, raw, _, _ in
                guard let info else { return }
                let owner = Unmanaged<FileChanges>.fromOpaque(info).takeUnretainedValue()
                let strings = unsafeBitCast(raw, to: NSArray.self) as? [String] ?? []
                owner.lock.withLock { owner.paths.formUnion(strings) }
            }, &context, roots as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1, UInt32(flags))
        if let stream {
            FSEventStreamSetDispatchQueue(stream, queue)
            FSEventStreamStart(stream)
        }
    }

    func take() -> Set<String> {
        lock.withLock {
            defer { paths.removeAll() }
            return paths
        }
    }
    func stop() {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            queue.sync {}
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }
}

extension HistoryStore {
    public func monitor(backgroundHelper: Bool = false) async {
        var endpoints = [String: String]()
        var telemetry: LocalTelemetry?
        defer { telemetry?.stop() }
        var roots = [String]()
        var watcher: FileChanges?
        var verification = [String: Date]()
        var pollTimes = [String: Date]()
        var next = [String: Date]()
        var full = [String: Date]()
        var previous = [String: CollectionPolicy]()
        defer { watcher?.stop() }
        while !Task.isCancelled {
            do {
                let profiles = try await profiles().filter(\.monitored)
                var policies = [String: CollectionPolicy]()
                for p in profiles { policies[p.id] = try await policy(p.id) }
                let active = profiles.filter { policies[$0.id]?.enabled == true }
                let requested = active.filter { policies[$0.id]?.live == true }.map(\.root)
                if roots != requested {
                    watcher?.stop()
                    roots = requested
                    watcher = FileChanges(roots: roots)
                }
                if backgroundHelper {
                    var requested = [String: String]()
                    for p in active where p.agent == .claude {
                        guard let settings = policies[p.id], settings.live, settings.exclusions.isEmpty,
                            let id = settings.telemetryID
                        else { continue }
                        for signal in ["logs", "metrics"] { requested["/\(id.uuidString)/v1/\(signal)"] = p.id }
                    }
                    if requested != endpoints {
                        telemetry?.stop()
                        telemetry = requested.isEmpty ? nil : try LocalTelemetry(store: self, paths: requested)
                        endpoints = requested
                    }
                }
                let paths = watcher?.take() ?? []
                for p in active {
                    guard let policy = policies[p.id] else { continue }
                    let daily = Date() >= (full[p.id] ?? .distantPast)
                    let initial = previous[p.id] != policy
                    do {
                        if initial || Date() >= (next[p.id] ?? .distantPast) {
                            if policy.live || initial || daily {
                                try await scan(p, live: policy.live, full: daily)
                            }
                            next[p.id] = Date().addingTimeInterval(300)
                            if daily { full[p.id] = Date().addingTimeInterval(86400) }
                        } else if policy.live {
                            let files = paths.compactMap { path -> URL? in
                                guard path.hasPrefix(p.root + "/") else { return nil }
                                let relative = String(path.dropFirst(p.root.count + 1))
                                let dirs = p.agent == .claude ? ["projects/"] : ["sessions/", "archived_sessions/"]
                                guard
                                    (relative == "history.jsonl" && policy.categories.contains(.prompt))
                                        || (relative.hasSuffix(".jsonl")
                                            && dirs.contains(where: { relative.hasPrefix($0) }))
                                else { return nil }
                                return URL(fileURLWithPath: path)
                            }
                            if !files.isEmpty { try await scan(p, live: true, changed: files) }
                        }
                    } catch ArchiveError.busy {
                        next[p.id] = Date().addingTimeInterval(10)
                    } catch {
                        await report(p.id, error: error, polling: false)
                        next[p.id] = Date().addingTimeInterval(300)
                    }
                    if policy.live, p.account == nil, p.agent.rawValue == p.id,
                        Date() >= (verification[p.id] ?? .distantPast)
                    {
                        verification[p.id] = Date().addingTimeInterval(300)
                        Task { _ = try? await verify(p) }
                    }
                    if policy.live, p.account != nil, initial || Date() >= (pollTimes[p.id] ?? .distantPast) {
                        pollTimes[p.id] = Date().addingTimeInterval(30)
                        Task {
                            do { try await refresh(p) } catch { await report(p.id, error: error, polling: true) }
                        }
                    }
                }
                previous = policies
            } catch { NSLog("History monitor could not read profiles") }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    func report(_ id: String, error: Error, polling: Bool) async {
        let field = polling ? "pollError" : "warning"
        let message =
            (error as? ArchiveError)?.errorDescription
            ?? (polling
                ? "Live data unavailable. Check login and CLI support."
                : "Scan incomplete. Check source and Keychain access.")
        try? await database.writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO source_coverage(profile,\(field)) VALUES(?,?)
                    ON CONFLICT(profile) DO UPDATE SET \(field)=excluded.\(field)
                    """, arguments: [id, message])
        }
    }
}
