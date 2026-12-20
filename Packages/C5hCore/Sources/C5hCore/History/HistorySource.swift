import CryptoKit
import Foundation

public enum HistoryCategory: String, CaseIterable, Sendable, Codable {
    case metadata = "Session titles and projects"
    case prompt = "User prompts"
    case response = "Assistant responses"
    case subagent = "Subagents"
    case tool = "Tool calls and arguments"
    case result = "Tool outputs"
    case extensions = "MCP and skills"
    case patch = "File edits and patches"
    case checkpoint = "File checkpoints"
    case attachment = "Images and documents"
    case artifact = "Generated artifacts"
    case tokens = "Token usage"
    case limits = "Quota and reset history"
    case cost = "Cost and plan history"
    case performance = "Performance and errors"
    case context = "Context and compaction"
}

public struct CollectionPolicy: Codable, Equatable, Sendable {
    public var enabled = false
    public var scan = true
    public var live = true
    public var preserve = true
    public var passiveClaude = false
    public var telemetryID: UUID?
    public var categories = Set(HistoryCategory.allCases)
    public var exclusions = [String]()
    public var days = 0
    public var limitMB = 0
    public var from = Date.distantPast
    public init() {}

    public func excludes(_ path: String) -> Bool {
        exclusions.contains { !$0.isEmpty && (path == $0 || path.hasPrefix($0 + "/")) }
    }
}

public struct AgentProfile: Identifiable, Hashable, Sendable {
    public let id: String
    public let agent: ProviderID
    public let root: String
    public var label: String
    public var account: String?
    public var identity: String?
    public var monitored = true
    public var color = "blue"
    public var icon = "person.crop.circle"

    public init(agent: ProviderID, root: String, label: String, id: String = UUID().uuidString) {
        self.id = id
        self.agent = agent
        self.root =
            URL(fileURLWithPath: (root as NSString).expandingTildeInPath)
            .standardizedFileURL.resolvingSymlinksInPath().path
        self.label = label
    }

    public static func standard(_ agent: ProviderID) -> Self {
        let path = ProcessInfo.processInfo.environment[agent.homeVariable]
        return Self(
            agent: agent, root: path.flatMap { $0.isEmpty ? nil : $0 } ?? "~/.\(agent.rawValue)",
            label: "Default", id: agent.rawValue)
    }

    public var environment: [String: String] {
        let base = EnvironmentResolver.defaultEnvironment()
        var env = base.filter {
            ["HOME", "PATH", "USER", "LANG", "TMPDIR", "SHELL", "TERM", "LOGNAME"].contains($0.key)
        }
        env[agent.homeVariable] = root
        return env
    }

    public func observedPlan(cli: URL) async -> (identity: String, plan: String)? {
        switch agent {
        case .claude:
            guard
                let raw = await ProviderAccountIdentity.runCapturingStdout(
                    executableURL: cli,
                    arguments: AuthStatus.arguments(providerID: .claude), environment: environment, timeoutSeconds: 10),
                let identity = ProviderAccountIdentity.accountKey(providerID: agent, authStatusOutput: raw),
                let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                let plan = obj["subscriptionType"] as? String
            else { return nil }
            return (identity, plan)
        case .codex:
            guard
                let raw = try? await CodexAppServerClient(executableURL: cli, environment: environment).read(.account),
                let identity = Self.codexIdentity(raw),
                let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
                let details = obj["account"] as? [String: Any],
                let plan = details["planType"] as? String
            else { return nil }
            return (identity, plan)
        }
    }

    public func identify(cli: URL) async -> String? {
        switch agent {
        case .claude:
            return await ProviderAccountIdentity.lookup(
                providerID: agent, executableURL: cli, environment: environment)()
        case .codex:
            guard let raw = try? await CodexAppServerClient(executableURL: cli, environment: environment).read(.account)
            else { return nil }
            return Self.codexIdentity(raw)
        }
    }

    public static func codexIdentity(_ raw: String) -> String? {
        guard let result = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
            let a = result["account"] as? [String: Any], a["type"] as? String == "chatgpt",
            let user = result["userId"] as? String ?? a["email"] as? String, !user.isEmpty
        else { return nil }
        let workspace = a["workspaceId"] as? String ?? a["workspaceName"] as? String ?? ""
        return historyDigest("codex|\(user.lowercased())|\(workspace)")
    }
}

extension ProviderID {
    public var homeVariable: String { self == .claude ? "CLAUDE_CONFIG_DIR" : "CODEX_HOME" }
}

public func historyDigest(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
}

public enum HistoryCapability: Sendable {
    case archive, live, identity, quota, tokens, billing, conversations, execution, accountSummary
}

public protocol HistorySource: Sendable {
    var capabilities: Set<HistoryCapability> { get }
    var profile: AgentProfile { get }
    func files(policy: CollectionPolicy) throws -> [URL]
    func decode(_ line: Data, state: inout TranscriptState, policy: CollectionPolicy) throws -> [HistoryEvent]
}

public struct TranscriptState: Codable, Sendable {
    public var session: String
    public var original: String?
    public var project: String?
    public var parent: String?
    public var model: String?
    public var previous: TokenBreakdown?
    public var subagent = false
    public var blockedCalls = Set<String>()
    public var extensions = Set<String>()
    public var delegates = Set<String>()
    public var excluded = false
    public var timestamp: Date?
    public init(session: String) { self.session = session }
}

public struct TokenBreakdown: Codable, Sendable {
    public var input, output, cacheRead, cacheWrite, reasoning, total: Int?
    public init(input: Int?, output: Int?, cacheRead: Int?, cacheWrite: Int?, reasoning: Int?, total: Int?) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.reasoning = reasoning
        self.total = total
    }
}

public struct HistoryEvent: Sendable {
    public var id: String
    public var session: String
    public var time: Date
    public var category: HistoryCategory
    public var model: String?
    public var tool: String?
    public var tags = Set<HistoryCategory>()
    public var body: Data?
    public var usage: TokenBreakdown?
    public var duration: Double?
    public var context: Int?
    public var amount: Double?
    public var status: String?
    public init(id: String, session: String, time: Date, category: HistoryCategory, body: Data? = nil) {
        self.id = id
        self.session = session
        self.time = time
        self.category = category
        self.body = body
    }
}
