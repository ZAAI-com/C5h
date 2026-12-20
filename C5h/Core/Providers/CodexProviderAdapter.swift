import Foundation
import C5hCore
import C5hStore

struct CodexProviderAdapter: ProviderAdapter {
    let id: ProviderID = .codex
    let displayName: String = ProviderID.codex.displayName
    private let backing: CLIBackedProviderAdapter
    private let cmdRepo: any CommandRunRepository

    init(
        runner: any CommandRunning,
        resolver: any CLIPathResolving,
        appSettings: any AppSettingsRepository,
        cmdRepo: any CommandRunRepository
    ) {
        self.backing = CLIBackedProviderAdapter(
            id: .codex,
            displayName: ProviderID.codex.displayName,
            executableName: ProviderID.codex.executableName,
            runner: runner,
            resolver: resolver,
            appSettings: appSettings
        )
        self.cmdRepo = cmdRepo
    }

    func runVersion() async -> ProviderStatus { await backing.runVersion() }
    func runAuthStatus() async -> ProviderStatus { await backing.runAuthStatus() }

    func runUsage() async throws -> UsageSnapshot {
        guard await backing.appSettings.permitsQuota(id) else {
            throw C5hError.providerNotConfigured("Quota monitoring is paused in Data Collection.")
        }
        let configured = try? await backing.appSettings.get(backing.settingsKey, as: String.self)
        guard let cliURL = await backing.resolver.resolveCLI(
            named: backing.executableName,
            configuredPath: configured
        ) else {
            throw C5hError.cliNotFound(backing.executableName)
        }
        let repo = cmdRepo
        return try await Usage.accountTagged(providerID: .codex, executableURL: cliURL).collect(
            logWriter: nil,
            onStart: { run in try await repo.create(run) },
            onComplete: { run in try await repo.update(run) }
        )
    }

    func runPrompt(_ input: TriggerPromptInput, runID: UUID) async throws -> CommandRun {
        let configured = try? await backing.appSettings.get(backing.settingsKey, as: String.self)
        guard let cliURL = await backing.resolver.resolveCLI(
            named: backing.executableName,
            configuredPath: configured
        ) else {
            throw C5hError.cliNotFound(backing.executableName)
        }
        return try await backing.runner.run(
            Prompt(providerID: .codex, executableURL: cliURL, input: input).spec(),
            runID: runID
        )
    }
}
