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
        // Read as output arrives and stop at the CLI's own exit, not at EOF: a
        // background child that inherited stdout would otherwise hold the read
        // open past the timeout (the killer only targets the CLI itself), the
        // same orphan case `CommandRunner` handles.
        let output = CapturedOutput()
        process.stdoutHandle?.readabilityHandler = { handle in
            let chunk = handle.availableData
            if !chunk.isEmpty { output.append(chunk) }
        }
        let killer = Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(timeoutSeconds))
            if !Task.isCancelled, process.isRunning { process.kill() }
        }
        let exitCode = await process.wait()
        killer.cancel()
        process.stdoutHandle?.readabilityHandler = nil
        if let handle = process.stdoutHandle { output.drainBuffered(handle) }
        try? process.stdoutHandle?.close()
        guard exitCode == 0 else { return nil }
        return String(data: output.data, encoding: .utf8)
    }
}

/// Stdout collected from a readability handler (which runs on a GCD queue) and
/// a final drain on the caller's task, so every access is behind the lock.
private final class CapturedOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()

    var data: Data {
        lock.lock()
        defer { lock.unlock() }
        return buffer
    }

    func append(_ chunk: Data) {
        lock.lock()
        buffer.append(chunk)
        lock.unlock()
    }

    /// Reads only what is already buffered in the pipe, without blocking on a
    /// descendant that still holds the write end open.
    func drainBuffered(_ handle: FileHandle) {
        let fd = handle.fileDescriptor
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBufferPointer { buf -> Int in
                Darwin.read(fd, buf.baseAddress, buf.count)
            }
            if count > 0 {
                append(Data(chunk[0..<count]))
            } else if count < 0, errno == EINTR {
                continue
            } else {
                break
            }
        }
    }
}
