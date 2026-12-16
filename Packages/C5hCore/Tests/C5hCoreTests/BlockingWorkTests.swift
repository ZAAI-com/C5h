import Foundation
import Testing
@testable import C5hCore

@Suite("Blocking work")
struct BlockingWorkTests {
    @Test("Waiting on child processes leaves the Swift thread pool free")
    func waitingLeavesThePoolFree() async throws {
        // More waiters than the pool has threads: each used to hold one in
        // waitpid until its child exited.
        let count = ProcessInfo.processInfo.activeProcessorCount + 2
        let processes = try (0..<count).map { _ in
            try DisclaimingSpawn.launch(
                executableURL: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["3"],
                stdout: .devNull,
                stderr: .devNull
            )
        }
        let waits = Task {
            await withTaskGroup(of: Int32.self) { group in
                for process in processes {
                    group.addTask { await process.wait() }
                }
                return await group.reduce(into: [Int32]()) { $0.append($1) }
            }
        }

        let started = Date()
        try await Task.sleep(for: .milliseconds(200))
        // Needs a free pool thread to run at all. The pool's thread limit
        // applies per priority, and background work runs at utility.
        await Task.detached(priority: .utility) {}.value
        #expect(Date().timeIntervalSince(started) < 2)

        processes.forEach { $0.kill() }
        #expect(await waits.value.count == count)
    }

    @Test("Cancelling a Claude usage probe stops it before its timeout")
    func cancellingAUsageProbeStopsIt() async throws {
        let dir = try TempDirectory.make()
        defer { try? TempDirectory.cleanup(dir) }
        // Never draws a prompt, so the probe would wait out its timeout.
        let script = dir.appendingPathComponent("silent-claude")
        FileManager.default.createFile(
            atPath: script.path,
            contents: "#!/bin/sh\nexec sleep 30\n".data(using: .utf8)
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let started = Date()
        let probe = Task {
            try await ClaudeUsageCollector(executableURL: script, timeoutSeconds: 20).collect()
        }
        try await Task.sleep(for: .milliseconds(300))
        probe.cancel()

        switch await probe.result {
        case .success:
            Issue.record("The probe returned a reading")
        case .failure(let error):
            #expect(error is CancellationError)
        }
        #expect(Date().timeIntervalSince(started) < 5)
    }
}
