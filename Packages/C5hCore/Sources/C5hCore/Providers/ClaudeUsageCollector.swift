import Foundation
import Darwin

/// PTY-drives the `claude` REPL with a `/usage` slash command and an injected
/// `statusLine` Node.js hook that emits a `C5H_RATE_LIMITS:{json}` sentinel.
/// Used by both the main app's `ClaudeProviderAdapter` and the background
/// `C5hHelper` polling loop.
///
/// The statusLine payload is authoritative for the account-wide limits. The
/// `/usage` screen itself is replayed too (`ClaudeUsageScreenReader`) because
/// it is the only place model-scoped weekly limits such as Fable's appear; its
/// sections are merged into the snapshot's raw payload once the dialog has
/// settled (refreshed), never from the cached frame it opens with.
public struct ClaudeUsageCollector: Sendable {
    /// PTY size. Wide enough that no line wraps; the row count matters to the
    /// screen replay because the renderer scrolls and repositions within it.
    public static let terminalRows = 40
    public static let terminalColumns = 1200
    /// Pause between Claude first drawing its input prompt and typing
    /// `/usage`, so the rest of that first frame lands before the keys.
    static let promptSettleSeconds: TimeInterval = 0.5
    /// When to type `/usage` anyway if no input prompt was recognized.
    static let promptFallbackSeconds: TimeInterval = 8
    /// Each poll waits up to this long for output before running its checks.
    static let pollIntervalSeconds: TimeInterval = 0.1
    /// A pause this long ends a burst of output early. Claude writes each
    /// frame in one go, so the pauses inside a frame are far shorter.
    static let burstGapSeconds: TimeInterval = 0.02
    /// Upper bound on what one poll drains, so a flood of output cannot hold
    /// off the deadline and cancellation checks.
    static let maxBytesPerPoll = 256 * 1024

    public var executableURL: URL
    public var environment: [String: String]
    public var timeoutSeconds: TimeInterval
    public var maxTranscriptCharacters: Int
    /// How long to wait for the statusLine payload once the dialog closed on
    /// a settled reading. Claude sometimes never runs the hook; the reading
    /// is then built from the screen instead of timing out.
    public var payloadGraceSeconds: TimeInterval
    /// How long to wait after sending `/usage` before closing it without a
    /// settled reading (no sections parsed, or the refresh never finished).
    /// A probe closed this way stores no screen reading: what the dialog shows
    /// until its refresh finishes are cached values.
    public var usageDialogFallbackSeconds: TimeInterval

    public init(
        executableURL: URL,
        environment: [String: String] = EnvironmentResolver.defaultEnvironment(),
        timeoutSeconds: TimeInterval = 30,
        maxTranscriptCharacters: Int = 64 * 1024,
        payloadGraceSeconds: TimeInterval = 8,
        usageDialogFallbackSeconds: TimeInterval = 5
    ) {
        self.executableURL = executableURL
        self.environment = environment
        self.timeoutSeconds = timeoutSeconds
        self.maxTranscriptCharacters = maxTranscriptCharacters
        self.payloadGraceSeconds = payloadGraceSeconds
        self.usageDialogFallbackSeconds = usageDialogFallbackSeconds
    }

    public func collect() async throws -> UsageSnapshot {
        // The probe blocks in poll and sleep for up to `timeoutSeconds`, so it
        // runs on a thread of its own (see BlockingWork). Caller cancellation
        // reaches the loop through `cancellation`.
        try await BlockingWork.runCancellable("C5h Claude usage probe") { cancellation in
            try collectBlocking(cancellation: cancellation)
        }
    }

    private func collectBlocking(cancellation: CancellationFlag) throws -> UsageSnapshot {
        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        var windowSize = winsize(
            ws_row: UInt16(Self.terminalRows),
            ws_col: UInt16(Self.terminalColumns),
            ws_xpixel: 0,
            ws_ypixel: 0
        )

        guard openpty(&masterFD, &slaveFD, nil, nil, &windowSize) == 0 else {
            throw C5hError.processLaunchFailed(Self.errnoMessage("openpty failed"))
        }

        let masterHandle = FileHandle(fileDescriptor: masterFD, closeOnDealloc: true)
        defer { try? masterHandle.close() }

        let inputFD = dup(slaveFD)
        let outputFD = dup(slaveFD)
        let errorFD = dup(slaveFD)
        close(slaveFD)

        guard inputFD >= 0, outputFD >= 0, errorFD >= 0 else {
            [inputFD, outputFD, errorFD]
                .filter { $0 >= 0 }
                .forEach { _ = Darwin.close($0) }
            throw C5hError.processLaunchFailed(Self.errnoMessage("dup failed"))
        }

        let inputHandle = FileHandle(fileDescriptor: inputFD, closeOnDealloc: true)
        let outputHandle = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
        let errorHandle = FileHandle(fileDescriptor: errorFD, closeOnDealloc: true)
        defer {
            try? inputHandle.close()
            try? outputHandle.close()
            try? errorHandle.close()
        }

        let statusPayloadURL = try Self.statusPayloadURL()
        var launchEnvironment = environment
        launchEnvironment["C5H_USAGE_STATUS_PATH"] = statusPayloadURL.path
        defer { try? FileManager.default.removeItem(at: statusPayloadURL) }

        let arguments = try claudeArguments(settingsJSON: settingsJSON())

        let launched: LaunchedProcess
        do {
            launched = try DisclaimingSpawn.launch(
                executableURL: executableURL,
                arguments: arguments,
                environment: launchEnvironment,
                workingDirectory: Self.safeWorkingDirectory(),
                stdin: .fileHandle(inputHandle),
                stdout: .fileHandle(outputHandle),
                stderr: .fileHandle(errorHandle)
            )
        } catch {
            throw C5hError.processLaunchFailed(String(describing: error))
        }

        let existingFlags = fcntl(masterFD, F_GETFL, 0)
        if existingFlags >= 0 {
            _ = fcntl(masterFD, F_SETFL, existingFlags | O_NONBLOCK)
        }

        var output = ""
        var decoder = UTF8StreamDecoder()
        var screenReader = ClaudeUsageScreenReader(rows: Self.terminalRows, columns: Self.terminalColumns)
        // Newest statusLine payload that parses. The probe answers once the
        // `/usage` dialog has closed, merging the screen reading only if the
        // dialog settled first.
        var payload: String?
        var promptShownAt: Date?
        var sentUsageCommand = false
        var sentUsageAt: Date?
        var dismissedUsageDialog = false
        var dismissedAt: Date?
        let startedAt = Date()
        let deadline = startedAt.addingTimeInterval(timeoutSeconds)

        defer {
            if launched.isRunning {
                try? Self.write("/exit\r", to: masterFD)
                usleep(150_000)
                if launched.isRunning {
                    launched.terminate()
                    usleep(150_000)
                }
                if launched.isRunning {
                    launched.kill()
                }
            }
            _ = launched.waitBlocking()
        }

        while Date() < deadline {
            if cancellation.isCancelled {
                throw CancellationError()
            }
            // Sampled before draining, so everything Claude wrote before it
            // exited is read in this pass.
            let exited = !launched.isRunning
            let bytes = try Self.readBurst(from: masterFD, window: Self.pollIntervalSeconds)
            if !bytes.isEmpty {
                let chunk = decoder.decode(bytes)
                if !chunk.isEmpty {
                    Self.append(chunk, to: &output, limit: maxTranscriptCharacters)
                    screenReader.feed(chunk, capturedAt: Date())
                    payload = Self.latestValidPayload(in: output) ?? payload
                }
            }
            payload = Self.validPayload(at: statusPayloadURL) ?? payload

            // Only a settled reading is merged: a dialog closed on the
            // fallback still showed its cached values, so it contributes none.
            if let payload, dismissedUsageDialog,
               let snapshot = Self.snapshot(payload: payload, screen: screenReader.settledScreen) {
                try? Self.write("/exit\r", to: masterFD)
                return snapshot
            }

            if payload == nil, let dismissedAt,
               Date().timeIntervalSince(dismissedAt) >= payloadGraceSeconds,
               let snapshot = Self.screenSnapshot(screenReader) {
                try? Self.write("/exit\r", to: masterFD)
                return snapshot
            }

            if exited {
                break
            }

            if !sentUsageCommand {
                // Type only once Claude has drawn its input prompt. Keys sent
                // while it starts up still show in the prompt, but the Enter
                // is lost and the dialog never opens.
                let now = Date()
                if promptShownAt == nil, screenReader.hasShownPrompt {
                    promptShownAt = now
                }
                let promptSettled = promptShownAt.map {
                    now.timeIntervalSince($0) >= Self.promptSettleSeconds
                } ?? false
                if promptSettled || now.timeIntervalSince(startedAt) >= Self.promptFallbackSeconds {
                    try Self.write("/usage\r", to: masterFD)
                    sentUsageCommand = true
                    sentUsageAt = now
                }
            }

            if sentUsageCommand, !dismissedUsageDialog {
                // Close the dialog once it shows readings with no refresh
                // pending, so the stored screen holds fresh values rather than
                // the cached frame it opens with.
                let waitedLongEnough = sentUsageAt.map {
                    Date().timeIntervalSince($0) >= usageDialogFallbackSeconds
                } ?? false
                if screenReader.isSettled || waitedLongEnough {
                    try Self.write("\u{1B}", to: masterFD)
                    dismissedUsageDialog = true
                    dismissedAt = Date()
                }
            }
        }

        // The dialog never closed (or Claude exited) after the payload came
        // in: the account-wide limits still count, with the settled screen
        // reading if there is one.
        if let payload, let snapshot = Self.snapshot(payload: payload, screen: screenReader.settledScreen) {
            return snapshot
        }
        if let snapshot = Self.screenSnapshot(screenReader) {
            return snapshot
        }
        if !launched.isRunning {
            throw C5hError.processLaunchFailed("Claude exited before reporting rate_limits")
        }
        throw C5hError.processTimedOutWithTranscript(Self.printableTranscript(output))
    }

    /// Newest sentinel payload in the transcript that parses. Renderer cursor
    /// moves can split a sentinel, so the hook's payload file is the usual
    /// source and this the fallback.
    private static func latestValidPayload(in output: String) -> String? {
        ClaudeUsageStatus.sentinelPayloads(in: output)
            .last { (try? ClaudeUsageStatus.parsePayload($0)) != nil }
    }

    private static func validPayload(at url: URL) -> String? {
        guard let payload = try? String(contentsOf: url, encoding: .utf8),
              !payload.isEmpty,
              (try? ClaudeUsageStatus.parsePayload(payload)) != nil else {
            return nil
        }
        return payload
    }

    /// A snapshot from the settled `/usage` reading alone, for when Claude
    /// never ran the statusLine hook. Only a settled reading counts: earlier
    /// frames show cached values.
    private static func screenSnapshot(_ reader: ClaudeUsageScreenReader) -> UsageSnapshot? {
        guard let screen = reader.settledScreen, let payload = screen.rateLimitsPayload else {
            return nil
        }
        return snapshot(payload: payload, screen: screen)
    }

    /// The payload stays byte-identical unless a screen reading exists to
    /// merge in.
    static func snapshot(payload: String, screen: ClaudeUsageScreen?) -> UsageSnapshot? {
        let rawJSON = screen.flatMap { ClaudeUsageScreen.merge($0, intoPayload: payload) } ?? payload
        guard let status = try? ClaudeUsageStatus.parsePayload(rawJSON) else {
            return nil
        }
        let capturedAt = Date()
        return UsageSnapshot(
            providerID: .claude,
            capturedAt: capturedAt,
            rawJSON: rawJSON,
            normalizedJSON: UsageNormalizer.encode(
                status.normalizedUsage(providerID: .claude, capturedAt: capturedAt)
            )
        )
    }

    private func claudeArguments(settingsJSON: String) throws -> [String] {
        ["--setting-sources", "local", "--settings", settingsJSON]
    }

    private func settingsJSON() throws -> String {
        let data = try JSONEncoder().encode(ClaudeSettings(statusLine: ClaudeStatusLine(command: Self.statusLineCommand)))
        guard let string = String(data: data, encoding: .utf8) else {
            throw C5hError.processLaunchFailed("Could not encode Claude statusLine settings")
        }
        return string
    }

    private static let statusLineCommand = """
    /usr/bin/env node -e 'let d="";process.stdin.setEncoding("utf8");process.stdin.on("data",c=>d+=c);process.stdin.on("end",()=>{try{const j=JSON.parse(d||"{}");if(j.rate_limits){const p=JSON.stringify({rate_limits:j.rate_limits});if(process.env.C5H_USAGE_STATUS_PATH){try{require("fs").writeFileSync(process.env.C5H_USAGE_STATUS_PATH,p)}catch(e){}}console.log("C5H_RATE_LIMITS:"+p)}}catch(e){}});'
    """

    /// What Claude writes within `window`, ending early once output pauses
    /// for `burstGapSeconds`. One read returns at most about 1 KB and Claude
    /// stalls until the PTY is drained, so reading as output arrives, rather
    /// than once per poll, keeps a full-width redraw (a single rule is 3.6 KB)
    /// from trailing by seconds.
    private static func readBurst(from fd: Int32, window: TimeInterval) throws -> [UInt8] {
        var bytes: [UInt8] = []
        let end = Date().addingTimeInterval(window)
        while bytes.count < maxBytesPerPoll {
            let remaining = end.timeIntervalSinceNow
            guard remaining > 0 else { break }
            let wait = bytes.isEmpty ? remaining : min(remaining, burstGapSeconds)
            guard try waitUntilReadable(fd, timeout: wait) else { break }
            guard let chunk = try readAvailable(from: fd), !chunk.isEmpty else {
                // Readable but nothing to read (end of file or a spurious
                // wakeup): sit out the window rather than spin.
                if bytes.isEmpty {
                    usleep(UInt32(max(0, end.timeIntervalSinceNow) * 1_000_000))
                }
                break
            }
            bytes.append(contentsOf: chunk)
        }
        return bytes
    }

    private static func waitUntilReadable(_ fd: Int32, timeout: TimeInterval) throws -> Bool {
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let milliseconds = Int32(max(1, (timeout * 1000).rounded(.up)))
        let ready = Darwin.poll(&descriptor, 1, milliseconds)
        if ready < 0 {
            if errno == EINTR { return false }
            throw C5hError.processLaunchFailed(errnoMessage("poll failed"))
        }
        // Hang-up counts too, so the read reports end of file or the error.
        return ready > 0 && descriptor.revents & Int16(POLLIN | POLLHUP) != 0
    }

    private static func readAvailable(from fd: Int32) throws -> [UInt8]? {
        var bytes = [UInt8](repeating: 0, count: 4096)
        let count = Darwin.read(fd, &bytes, bytes.count)
        if count > 0 {
            return Array(bytes.prefix(count))
        }
        if count == 0 {
            return []
        }
        if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
            return nil
        }
        throw C5hError.processLaunchFailed(errnoMessage("read failed"))
    }

    private static func write(_ string: String, to fd: Int32) throws {
        let data = Data(string.utf8)
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, base.advanced(by: offset), buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw C5hError.processLaunchFailed(errnoMessage("write failed"))
                }
                offset += written
            }
        }
    }

    private static func append(_ chunk: String, to output: inout String, limit: Int) {
        output.append(chunk)
        guard limit > 0, output.count > limit else { return }
        output.removeFirst(output.count - limit)
    }

    private static func printableTranscript(_ output: String) -> String {
        output
            .replacingOccurrences(of: "\u{1B}", with: "<ESC>")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func errnoMessage(_ prefix: String) -> String {
        "\(prefix): \(String(cString: strerror(errno)))"
    }

    private static func statusPayloadURL() throws -> URL {
        let dir = safeWorkingDirectory()
            .appendingPathComponent("usage-probes", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(UUID().uuidString).appendingPathExtension("json")
    }

    /// Working directory for the usage collector subprocess.
    ///
    /// Avoid `$HOME`: launching `claude` there causes it to enumerate the home
    /// directory on startup, which trips TCC prompts for `~/Library/Containers/*`
    /// ("access data from other apps") and file-provider mounts like `~/OneDrive`.
    /// The app's Application Support directory is owned by C5h and TCC-safe.
    ///
    /// Exposed so `ClaudeLocalActivityDetector` can exclude the session files
    /// Claude Code writes for this cwd (each probe creates one) when it scans
    /// `~/.claude/projects` for real user activity. Both components must agree
    /// on the directory: if the probe launched somewhere the detector does not
    /// exclude, the probe's own transcript would read as user activity and
    /// re-arm the quota-consuming probe on every tick.
    static func probeWorkingDirectory() -> URL {
        safeWorkingDirectory()
    }

    /// Never optional: resolving Application Support can fail (sandbox or
    /// container setup problems), and returning nil there used to launch the
    /// probe in the inherited cwd while the detector excluded nothing. The
    /// temporary directory is an always-available, TCC-safe, C5h-owned
    /// fallback that keeps the two components in agreement.
    private static func safeWorkingDirectory() -> URL {
        let fm = FileManager.default
        let support = try? fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dir = (support ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true))
            .appendingPathComponent("C5h", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}

private struct ClaudeSettings: Encodable {
    var statusLine: ClaudeStatusLine
}

private struct ClaudeStatusLine: Encodable {
    var type = "command"
    var command: String
}
