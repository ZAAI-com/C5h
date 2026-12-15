import Foundation
import CryptoKit

/// Resolves the provider account currently logged in to a CLI, so a usage
/// snapshot can record which account it describes. One Mac can switch between
/// several Claude logins; without the tag their readings merge into one
/// history (a 7d reading jumping 24% -> 0% -> 24% across a switch, windows
/// from one account clipping the other's, the scheduler seeing another
/// account's open window).
public typealias AccountKeyLookup = @Sendable () async -> String?

public enum ProviderAccountIdentity {
    /// Upper bound for one `auth status` call. It is a local read, but CLI
    /// startup makes it take about 1 to 2s, so hitting this means the CLI is
    /// wedged; the snapshot is then simply left untagged. `Usage.collect` runs
    /// it twice per probe, inside the probe lock, so that time adds to how long
    /// the lock is held (see `ActualWindow5hRepository.awaitActiveWindow`).
    public static let lookupTimeoutSeconds: TimeInterval = 10

    /// Opaque, stable key for the account described by `auth status` output.
    /// Never the raw email: the database is copied into debug bundles. Email
    /// and organization together, because seats on a team plan share an
    /// organization but carry their own limits. Returns nil when the provider
    /// has no identity source (Codex) or the output lacks either field.
    public static func accountKey(providerID: ProviderID, authStatusOutput stdout: String) -> String? {
        guard providerID == .claude,
              let data = stdout.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (object["loggedIn"] as? Bool) != false,
              let email = (object["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let orgID = (object["orgId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !email.isEmpty, !orgID.isEmpty
        else { return nil }
        return accountKey(email: email, orgID: orgID)
    }

    static func accountKey(email: String, orgID: String) -> String {
        let digest = SHA256.hash(data: Data("\(email.lowercased())|\(orgID.lowercased())".utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// A lookup that runs the provider's `auth status` command and derives the
    /// account key from it. Codex has no identity source yet, so its lookup
    /// returns nil without launching anything.
    public static func lookup(
        providerID: ProviderID,
        executableURL: URL,
        environment: [String: String] = EnvironmentResolver.defaultEnvironment(),
        timeoutSeconds: TimeInterval = lookupTimeoutSeconds
    ) -> AccountKeyLookup {
        {
            guard providerID == .claude else { return nil }
            guard let output = await runCapturingStdout(
                executableURL: executableURL,
                arguments: AuthStatus.arguments(providerID: providerID),
                environment: environment,
                timeoutSeconds: timeoutSeconds
            ) else { return nil }
            return accountKey(providerID: providerID, authStatusOutput: output)
        }
    }

    /// Runs a short command and returns its stdout, or nil when it cannot be
    /// launched, exits non-zero, or exceeds `timeoutSeconds`. Deliberately not
    /// recorded as a `CommandRun`: it runs twice per usage poll and would
    /// flood the command log.
    static func runCapturingStdout(
        executableURL: URL,
        arguments: [String],
        environment: [String: String],
        timeoutSeconds: TimeInterval
    ) async -> String? {
        let process: LaunchedProcess
        do {
            process = try DisclaimingSpawn.launch(
                executableURL: executableURL,
                arguments: arguments,
                environment: environment,
                stdin: .devNull,
                stdout: .pipe,
                stderr: .devNull
            )
        } catch {
            return nil
        }
        // Reading and the timeout run on a thread of their own. On a shared
        // pool (Swift concurrency's one thread per core, or GCD's workers)
        // they can wait behind other blocked or busy work, and the timeout
        // could then fire seconds late: seen on a 3-core CI runner.
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        let data = await withCheckedContinuation { (cont: CheckedContinuation<Data, Never>) in
            let thread = Thread {
                cont.resume(returning: readEndingByDeadline(process: process, deadline: deadline))
            }
            thread.name = "C5h account lookup"
            thread.start()
        }
        // The CLI has exited or been killed by now, so this returns at once.
        let exitCode = await process.wait()
        try? process.stdoutHandle?.close()
        guard exitCode == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Reads the CLI's stdout (see `readUntilExit`), then makes sure the CLI
    /// is gone by `deadline`: it may close stdout and keep running, and is
    /// killed once the deadline passes.
    private static func readEndingByDeadline(process: LaunchedProcess, deadline: Date) -> Data {
        let data = process.stdoutHandle.map {
            readUntilExit(fd: $0.fileDescriptor, process: process, deadline: deadline)
        } ?? Data()
        while process.isRunning, Date() < deadline {
            usleep(20_000)
        }
        if process.isRunning { process.kill() }
        return data
    }

    /// Reads stdout until EOF, or until the CLI itself has exited and nothing
    /// more is buffered, or until `deadline`. Not to EOF alone: a background
    /// child that inherited stdout would hold the pipe open past the timeout
    /// (the timeout kill only targets the CLI). One reader owns the descriptor, so
    /// chunks cannot be split or reordered between readers.
    private static func readUntilExit(fd: Int32, process: LaunchedProcess, deadline: Date) -> Data {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        while Date() < deadline {
            descriptor.revents = 0
            let ready = poll(&descriptor, 1, 50)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready > 0 {
                let count = chunk.withUnsafeMutableBufferPointer { buf -> Int in
                    Darwin.read(fd, buf.baseAddress, buf.count)
                }
                if count > 0 {
                    data.append(contentsOf: chunk[0..<count])
                    continue
                }
                if count == 0 { break }
                if errno == EINTR || errno == EAGAIN { continue }
                break
            }
            // Nothing arrived for 50 ms: done once the CLI has exited, or once
            // the timeout has passed. The CLI can write its last bytes and
            // exit right after the poll gave up, so read what is buffered
            // before stopping on its exit.
            if !process.isRunning {
                drainBuffered(fd: fd, into: &data, chunk: &chunk, deadline: deadline)
                break
            }
        }
        return data
    }

    /// Reads whatever the pipe already holds without waiting for more (the
    /// descriptor is non-blocking), so a descendant still holding the write
    /// end cannot stall it.
    private static func drainBuffered(fd: Int32, into data: inout Data, chunk: inout [UInt8], deadline: Date) {
        while Date() < deadline {
            let count = chunk.withUnsafeMutableBufferPointer { buf -> Int in
                Darwin.read(fd, buf.baseAddress, buf.count)
            }
            if count > 0 {
                data.append(contentsOf: chunk[0..<count])
            } else if count < 0, errno == EINTR {
                continue
            } else {
                return
            }
        }
    }
}
