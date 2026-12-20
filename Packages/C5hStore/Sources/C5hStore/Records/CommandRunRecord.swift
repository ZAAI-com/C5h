import Foundation
import GRDB
import C5hCore

struct CommandRunRecord: Codable, FetchableRecord, PersistableRecord {
    static let databaseTableName = "command_runs"

    var id: String
    var profileID: String?
    var providerId: String
    var runType: String
    var command: String
    var argumentsJson: String
    var cwd: String?
    var startedAt: String
    var endedAt: String?
    var exitCode: Int?
    var status: String
    var stdoutPath: String?
    var stderrPath: String?
    var parsedEventsJson: String?
    var error: String?
    var toolVersion: String?
    var ownerPid: Int?

    enum CodingKeys: String, CodingKey {
        case id
        case profileID = "profile_id"
        case providerId = "provider_id"
        case runType = "run_type"
        case command
        case argumentsJson = "arguments_json"
        case cwd
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case exitCode = "exit_code"
        case status
        case stdoutPath = "stdout_path"
        case stderrPath = "stderr_path"
        case parsedEventsJson = "parsed_events_json"
        case error
        case toolVersion = "tool_version"
        case ownerPid = "owner_pid"
    }

    init(from run: CommandRun) {
        self.id = run.id.uuidString
        self.profileID = run.profileID
        self.providerId = run.providerID.rawValue
        self.runType = run.commandName.rawValue
        self.command = run.command
        self.argumentsJson = run.argumentsJSON
        self.cwd = run.workingDirectory
        self.startedAt = DateTimeService.formatUTC(run.startedAt)
        self.endedAt = run.endedAt.map(DateTimeService.formatUTC)
        self.exitCode = run.exitCode.map { Int($0) }
        self.status = run.status.rawValue
        self.stdoutPath = run.stdoutPath
        self.stderrPath = run.stderrPath
        self.parsedEventsJson = run.parsedEventsJSON
        self.error = run.errorMessage
        self.toolVersion = run.toolVersion
        self.ownerPid = run.ownerPID.map { Int($0) }
    }

    /// Decode this row for the Logs list, keeping rows that no longer map to
    /// the current domain types visible as `.unreadable` instead of throwing.
    func toEntry() -> CommandRunEntry {
        if let run = try? toCommandRun() {
            return .readable(run)
        }
        // Best-effort timestamp so the placeholder still sorts by time and can
        // show when the run happened.
        return .unreadable(id: id, startedAt: DateTimeService.parseUTC(startedAt))
    }

    func toCommandRun() throws -> CommandRun {
        guard
            let uuid = UUID(uuidString: id),
            let pid = ProviderID(rawValue: providerId),
            let commandName = CommandName(rawValue: runType),
            let started = DateTimeService.parseUTC(startedAt),
            let st = CommandRunStatus(rawValue: status)
        else {
            throw C5hError.databaseError("Invalid CommandRunRecord: \(id)")
        }
        return CommandRun(
            id: uuid,
            providerID: pid,
            profileID: profileID,
            commandName: commandName,
            command: command,
            argumentsJSON: argumentsJson,
            workingDirectory: cwd,
            startedAt: started,
            endedAt: endedAt.flatMap(DateTimeService.parseUTC),
            exitCode: exitCode.map { Int32($0) },
            status: st,
            stdoutPath: stdoutPath,
            stderrPath: stderrPath,
            parsedEventsJSON: parsedEventsJson,
            errorMessage: error,
            toolVersion: toolVersion,
            ownerPID: ownerPid.map { Int32($0) }
        )
    }
}
