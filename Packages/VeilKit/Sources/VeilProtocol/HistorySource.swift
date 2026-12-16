/// Wire values for ImportedSessionCandidate.source. Older logs lack client metadata.
public enum HistorySource: String, Sendable, CaseIterable, Codable {
    case claudeProjects = "claude_projects"
    case claudeDesktop = "claude_desktop"
    case claudeCLI = "claude_cli"
    case codexSessions = "codex_sessions"
    case codexDesktop = "codex_desktop"
    case codexCLI = "codex_cli"
    case devinDesktop = "devin_desktop"

    public static let scanLimit = 250
    public static let batchSize = 20

    public enum Client: Sendable { case desktop, cli, other }

    public var driver: String {
        switch self {
        case .claudeProjects, .claudeDesktop, .claudeCLI: "claude"
        case .codexSessions, .codexDesktop, .codexCLI: "codex"
        case .devinDesktop: "devin"
        }
    }

    public var client: Client {
        switch self {
        case .claudeDesktop, .codexDesktop, .devinDesktop: .desktop
        case .claudeCLI, .codexCLI: .cli
        default: .other
        }
    }
}
