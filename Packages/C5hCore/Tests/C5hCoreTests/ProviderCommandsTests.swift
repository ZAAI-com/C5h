import Foundation
import Testing
@testable import C5hCore

@Suite("ProviderCommands")
struct ProviderCommandsTests {
    private let claudeURL = URL(fileURLWithPath: "/opt/homebrew/bin/claude")
    private let codexURL = URL(fileURLWithPath: "/usr/local/bin/codex")

    @Test("Version builds provider version specs")
    func versionCommand() {
        let claude = Version(providerID: .claude, executableURL: claudeURL).spec()
        #expect(claude.providerID == .claude)
        #expect(claude.commandName == .version)
        #expect(claude.executableURL == claudeURL)
        #expect(claude.arguments == ["--version"])
        #expect(claude.timeoutSeconds == 10)
        #expect(Version.displayCommand(providerID: .claude) == "claude --version")

        let codex = Version(providerID: .codex, executableURL: codexURL).spec()
        #expect(codex.providerID == .codex)
        #expect(codex.commandName == .version)
        #expect(codex.arguments == ["--version"])
        #expect(Version.displayCommand(providerID: .codex) == "codex --version")
    }

    @Test("AuthStatus builds provider auth specs and parses auth state")
    func authStatusCommand() {
        let claude = AuthStatus(providerID: .claude, executableURL: claudeURL).spec()
        #expect(claude.commandName == .authStatus)
        #expect(claude.arguments == ["auth", "status", "--json"])
        #expect(claude.timeoutSeconds == 10)
        #expect(AuthStatus.displayCommand(providerID: .claude) == "claude auth status --json")
        #expect(AuthStatus.isAuthenticated(
            providerID: .claude,
            stdout: #"{"loggedIn":true}"#,
            exitCode: 0
        ))
        #expect(!AuthStatus.isAuthenticated(
            providerID: .claude,
            stdout: #"{"loggedIn":false}"#,
            exitCode: 0
        ))

        let codex = AuthStatus(providerID: .codex, executableURL: codexURL).spec()
        #expect(codex.commandName == .authStatus)
        #expect(codex.arguments == ["login", "status"])
        #expect(AuthStatus.displayCommand(providerID: .codex) == "codex login status")
        #expect(AuthStatus.isAuthenticated(
            providerID: .codex,
            stdout: "Logged in using ChatGPT",
            exitCode: 0
        ))
        #expect(!AuthStatus.isAuthenticated(
            providerID: .codex,
            stdout: "Not logged in",
            exitCode: 0
        ))
        // codex 0.132 prints the status to stderr with empty stdout.
        #expect(AuthStatus.isAuthenticated(
            providerID: .codex,
            stdout: "",
            stderr: "Logged in using ChatGPT",
            exitCode: 0
        ))
        #expect(!AuthStatus.isAuthenticated(
            providerID: .codex,
            stdout: "",
            stderr: "Not logged in",
            exitCode: 0
        ))
    }

    @Test("Usage builds Claude usage launch arguments")
    func usageCommand() throws {
        let usage = Usage(providerID: .claude, executableURL: claudeURL)
        #expect(usage.timeoutSeconds == 30)
        #expect(try usage.claudeArguments(settingsJSON: "{}") == [
            "--setting-sources", "local",
            "--settings", "{}"
        ])
        #expect(
            Usage.displayCommand(providerID: .claude)
                == "claude --setting-sources local --settings '<C5h statusLine usage hook>'"
        )

        let codexUsage = Usage(providerID: .codex, executableURL: codexURL)
        #expect(Usage.displayCommand(providerID: .codex) == "codex app-server -> account/rateLimits/read")
        do {
            _ = try codexUsage.claudeArguments(settingsJSON: "{}")
            Issue.record("Codex usage command should be unavailable")
        } catch {
            #expect(String(describing: error).contains("Codex usage reset detection is unavailable"))
        }
    }

    @Test("Usage lock contention skips before creating a command run")
    func usageCommandLockContentionSkipsBeforeCommandRun() async throws {
        let dir = try TempDirectory.make()
        defer { try? TempDirectory.cleanup(dir) }
        let lockConfig = UsageProbeLockConfiguration(directory: dir)
        let acquiredLock = try UsageProbeLock.acquire(providerID: .claude, configuration: lockConfig)
        let lock = try #require(acquiredLock)
        let recorder = RunRecorder()
        let usage = Usage(
            providerID: .claude,
            executableURL: URL(fileURLWithPath: "/bin/echo"),
            timeoutSeconds: 0.1,
            lockConfiguration: lockConfig
        )

        do {
            _ = try await usage.collect(onStart: { run in await recorder.recordStart(run) })
            Issue.record("Second usage command should skip while provider lock is held")
        } catch C5hError.usageRefreshAlreadyRunning(let providerID) {
            #expect(providerID == .claude)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        let calls = await recorder.calls
        #expect(calls.isEmpty)
        _ = lock
    }

    @Test("Claude usage timeout writes bounded PTY transcript to stderr log")
    func claudeUsageTimeoutWritesTranscript() async throws {
        let dir = try TempDirectory.make()
        defer { try? TempDirectory.cleanup(dir) }
        let script = dir.appendingPathComponent("hanging-claude")
        FileManager.default.createFile(
            atPath: script.path,
            contents: "#!/bin/sh\nprintf 'fake claude banner\\n'\nprintf 'args:%s\\n' \"$*\"\nsleep 5\n".data(using: .utf8)
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let store = CommandRunStore()
        let usage = Usage(
            providerID: .claude,
            executableURL: script,
            // 2s (not 0.5s): the collector drains the PTY every 0.1s until the
            // deadline, so a very short timeout captures too few reads and the
            // transcript can come back empty under concurrent test load. The
            // fake script sleeps 5s, so the probe still times out well before it.
            timeoutSeconds: 2,
            lockConfiguration: UsageProbeLockConfiguration(directory: dir.appendingPathComponent("locks"))
        )

        do {
            _ = try await usage.collect(
                logWriter: DiskLogWriter(baseDirectory: dir.appendingPathComponent("logs")),
                onComplete: { run in await store.record(run) }
            )
            Issue.record("Hanging Claude usage command should time out")
        } catch C5hError.processTimedOut {
            // expected
        } catch {
            Issue.record("Unexpected error: \(error)")
        }

        let completedOptional = await store.completed
        let completed = try #require(completedOptional)
        #expect(completed.status == .timedOut)
        #expect(completed.errorMessage == "processTimedOut")
        let stderrPath = try #require(completed.stderrPath)
        let stderr = try String(contentsOf: URL(fileURLWithPath: stderrPath), encoding: .utf8)
        #expect(stderr.contains("processTimedOut"))
        #expect(stderr.contains("fake claude banner"))
        #expect(stderr.contains("args:--setting-sources local --settings"))
    }

    @Test("Claude usage collector reads statusLine payload file")
    func claudeUsageCollectorReadsStatusPayloadFile() async throws {
        let dir = try TempDirectory.make()
        defer { try? TempDirectory.cleanup(dir) }
        let script = dir.appendingPathComponent("file-backed-claude")
        FileManager.default.createFile(
            atPath: script.path,
            contents: """
            #!/bin/sh
            printf 'fake claude banner\\n'
            if [ -n "$C5H_USAGE_STATUS_PATH" ]; then
              printf '%s' '{"rate_limits":{"five_hour":{"used_percentage":42,"resets_at":1778373600},"seven_day":{"used_percentage":57,"resets_at":1778893200}}}' > "$C5H_USAGE_STATUS_PATH"
            fi
            sleep 5
            """.data(using: .utf8)
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let store = CommandRunStore()
        let usage = Usage(
            providerID: .claude,
            executableURL: script,
            timeoutSeconds: 2,
            lockConfiguration: UsageProbeLockConfiguration(directory: dir.appendingPathComponent("locks"))
        )

        let snapshot = try await usage.collect(
            logWriter: DiskLogWriter(baseDirectory: dir.appendingPathComponent("logs")),
            onComplete: { run in await store.record(run) }
        )

        let completed = try #require(await store.completed)
        #expect(completed.status == .succeeded)
        #expect(snapshot.rawJSON.contains(#""used_percentage":42"#))
        #expect(snapshot.normalizedJSON.contains(#""usedPercentage":42"#))
        // No /usage screen was drawn, so the payload is stored untouched.
        #expect(snapshot.rawJSON == #"{"rate_limits":{"five_hour":{"used_percentage":42,"resets_at":1778373600},"seven_day":{"used_percentage":57,"resets_at":1778893200}}}"#)
    }

    @Test("Claude usage collector accepts a weekly-only payload")
    func claudeUsageCollectorAcceptsWeeklyOnlyPayload() async throws {
        let dir = try TempDirectory.make()
        defer { try? TempDirectory.cleanup(dir) }
        let payload = #"{"rate_limits":{"seven_day":{"used_percentage":69,"resets_at":1796666400}}}"#
        let script = try Self.makeFakeClaude(in: dir, frames: [], payload: payload)

        let store = CommandRunStore()
        let usage = Usage(
            providerID: .claude,
            executableURL: script,
            timeoutSeconds: 2,
            lockConfiguration: UsageProbeLockConfiguration(directory: dir.appendingPathComponent("locks"))
        )

        let snapshot = try await usage.collect(
            logWriter: DiskLogWriter(baseDirectory: dir.appendingPathComponent("logs")),
            onComplete: { run in await store.record(run) }
        )

        let completed = try #require(await store.completed)
        #expect(completed.status == .succeeded)
        #expect(snapshot.rawJSON == payload)
        // Weekly-only: the normalized window is the weekly one.
        #expect(snapshot.normalizedJSON.contains(#""usedPercentage":69"#))
        #expect(snapshot.normalizedJSON.contains(#""windowEndsAt":"2026-12-07T18:00:00Z""#))
    }

    @Test("Claude usage collector stores the /usage screen sections, Fable included")
    func claudeUsageCollectorStoresUsageScreen() async throws {
        let dir = try TempDirectory.make()
        defer { try? TempDirectory.cleanup(dir) }
        let payload = #"{"rate_limits":{"seven_day":{"used_percentage":69,"resets_at":1796666400}}}"#
        // printf format: \033 is ESC, %% a literal percent sign.
        let (screen, _) = Self.usageDialogFrame()
        // The refresh finishes: its line is erased, which settles the dialog.
        let refreshed = #"\033[2K"#
        let script = try Self.makeFakeClaude(in: dir, frames: [screen, refreshed], payload: payload)

        let store = CommandRunStore()
        let usage = Usage(
            providerID: .claude,
            executableURL: script,
            timeoutSeconds: 4,
            lockConfiguration: UsageProbeLockConfiguration(directory: dir.appendingPathComponent("locks"))
        )

        let snapshot = try await usage.collect(
            logWriter: DiskLogWriter(baseDirectory: dir.appendingPathComponent("logs")),
            onComplete: { run in await store.record(run) }
        )

        let completed = try #require(await store.completed)
        #expect(completed.status == .succeeded)
        #expect(snapshot.rawJSON.contains(#""c5h_usage_screen""#))
        let status = try ClaudeUsageStatus.parsePayload(snapshot.rawJSON)
        #expect(status.sevenDay?.usedPercentage == 69)
        let screenReading = try #require(status.usageScreen)
        #expect(screenReading.weeklyModelLimits(asOf: Date())["Fable"]?.usedPercentage == 100)
        #expect(screenReading.sections.first { $0.scope == ClaudeUsageScreen.allModelsScope }?.usedPercentage == 70)
    }

    @Test("Claude usage collector falls back to the settled screen when no payload arrives")
    func claudeUsageCollectorFallsBackToScreen() async throws {
        let dir = try TempDirectory.make()
        defer { try? TempDirectory.cleanup(dir) }
        let (screen, reset) = Self.usageDialogFrame()
        // Claude never runs the statusLine hook: no payload file, no sentinel.
        let script = try Self.makeFakeClaude(in: dir, frames: [screen, #"\033[2K"#], payload: nil)

        let started = Date()
        let snapshot = try await ClaudeUsageCollector(
            executableURL: script,
            timeoutSeconds: 10,
            payloadGraceSeconds: 1
        ).collect()

        #expect(Date().timeIntervalSince(started) < 8)
        #expect(snapshot.rawJSON.contains(#""c5h_rate_limits_source":"usage_screen""#))
        let status = try ClaudeUsageStatus.parsePayload(snapshot.rawJSON)
        #expect(status.fiveHour == nil)
        #expect(status.sevenDay?.usedPercentage == 70)
        #expect(status.sevenDay?.resetsAt == reset)
        #expect(status.usageScreen?.weeklyModelLimits(asOf: Date())["Fable"]?.usedPercentage == 100)
    }

    @Test("Claude usage collector stores no screen reading when the dialog never settles")
    func claudeUsageCollectorSkipsUnsettledScreen() async throws {
        let dir = try TempDirectory.make()
        defer { try? TempDirectory.cleanup(dir) }
        let payload = #"{"rate_limits":{"seven_day":{"used_percentage":69,"resets_at":1796666400}}}"#
        // The refresh line is never erased: the dialog only ever shows its
        // cached values, so the probe closes it on the fallback.
        let (screen, _) = Self.usageDialogFrame()
        let script = try Self.makeFakeClaude(in: dir, frames: [screen], payload: payload)

        let started = Date()
        let snapshot = try await ClaudeUsageCollector(
            executableURL: script,
            timeoutSeconds: 10,
            usageDialogFallbackSeconds: 1
        ).collect()

        #expect(Date().timeIntervalSince(started) < 8)
        // The account-wide limits still count; the cached screen is dropped.
        #expect(snapshot.rawJSON == payload)
        let status = try ClaudeUsageStatus.parsePayload(snapshot.rawJSON)
        #expect(status.sevenDay?.usedPercentage == 69)
        #expect(status.usageScreen == nil)
    }

    /// The `/usage` dialog as a printf format (\033 is ESC, %% a literal
    /// percent sign): all models 70%, Fable 100%, both resetting at 7pm Berlin
    /// three days from now (the parser rejects resets in the past), followed
    /// by the pending-refresh line. Returns the reset it shows.
    private static func usageDialogFrame() -> (String, Date) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        calendar.locale = Locale(identifier: "en_US_POSIX")
        let day = calendar.date(byAdding: .day, value: 3, to: Date())!
        let reset = calendar.date(bySettingHour: 19, minute: 0, second: 0, of: day)!
        let month = calendar.shortMonthSymbols[calendar.component(.month, from: reset) - 1]
        let resets = "\\033[3GResets\\033[10G\(month)\\033[14G\(calendar.component(.day, from: reset))"
            + "\\033[17Gat\\033[20G7pm\\033[24G(Europe/Berlin)"
        let frame = [
            #"\033[3GCurrent\033[11Gweek\033[16G(all\033[21Gmodels)\r\n\r\n"#,
            #"\033[3G\342\226\210\342\226\210\033[54G70%%\033[58Gused\r\n\r\n"#,
            resets + #"\r\n\r\n\r\n"#,
            #"\033[3GCurrent\033[11Gweek\033[16G(Fable)\r\n\r\n"#,
            #"\033[3G\342\226\210\342\226\210\033[54G100%%\033[59Gused\r\n\r\n"#,
            resets + #"\r\n\r\n"#,
            #"\033[3GRefreshing\033[14Gusage...\r"#,
        ].joined()
        return (frame, reset)
    }

    /// A stand-in `claude` that writes the statusLine hook's payload file the
    /// way the real hook does (nil: the hook never runs). With frames, it
    /// first draws the input prompt and draws the frames only once `/usage`
    /// is typed, so the probe has to spot the prompt within its timeout
    /// (shorter than the typing fallback).
    private static func makeFakeClaude(in dir: URL, frames: [String], payload: String?) throws -> URL {
        let script = dir.appendingPathComponent("weekly-claude")
        let drawScreen = frames.isEmpty ? ":" : """
            printf '\\342\\235\\257 \\r\\n'
            read -r command
            if [ "$command" = "/usage" ]; then
            \(frames.map { "printf '\($0)'" }.joined(separator: "\nsleep 0.2\n"))
            fi
            """
        let writePayload = payload.map {
            """
            if [ -n "$C5H_USAGE_STATUS_PATH" ]; then
              printf '%s' '\($0)' > "$C5H_USAGE_STATUS_PATH"
            fi
            """
        } ?? ":"
        FileManager.default.createFile(
            atPath: script.path,
            contents: """
            #!/bin/sh
            printf 'fake claude banner\\n'
            \(drawScreen)
            \(writePayload)
            sleep 5
            """.data(using: .utf8)
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    @Test("Prompt builds provider prompt specs")
    func promptCommand() {
        let input = TriggerPromptInput(prompt: "do work", projectPath: "/tmp/project")

        let claude = Prompt(providerID: .claude, executableURL: claudeURL, input: input).spec()
        #expect(claude.commandName == .prompt)
        #expect(claude.arguments == ["-p", "do work"])
        #expect(claude.workingDirectory?.path == "/tmp/project")
        #expect(claude.timeoutSeconds == 60 * 60 * 6)
        #expect(Prompt.displayCommand(providerID: .claude, prompt: "do work") == "claude -p 'do work'")

        let codex = Prompt(providerID: .codex, executableURL: codexURL, input: input).spec()
        #expect(codex.commandName == .prompt)
        #expect(codex.arguments == ["exec", "--skip-git-repo-check", "do work"])
        #expect(codex.workingDirectory?.path == "/tmp/project")
        #expect(codex.timeoutSeconds == 60 * 60 * 6)
        #expect(Prompt.displayCommand(providerID: .codex, prompt: "do work") == "codex exec --skip-git-repo-check 'do work'")
    }

    @Test("ProviderHealthState requires successful auth before ready")
    func healthStateRequiresAuth() {
        #expect(ProviderHealthState(from: ProviderStatus(
            providerID: .claude,
            isInstalled: true,
            isAuthenticated: true
        )) == .ready)
        #expect(ProviderHealthState(from: ProviderStatus(
            providerID: .claude,
            isInstalled: true,
            isAuthenticated: false
        )) == .authMissing)
        #expect(ProviderHealthState(from: ProviderStatus(
            providerID: .claude,
            isInstalled: true,
            isAuthenticated: nil
        )) == .unknown)
    }
}

actor CommandRunStore {
    var completed: CommandRun?

    func record(_ run: CommandRun) {
        completed = run
    }
}
