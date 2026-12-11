import Foundation

/// Functional domains that Veil's built-in host MCP tools are grouped into for
/// per-group, per-agent, and per-project enablement in the UI and host.
public enum VPBuiltinMcpGroup: String, CaseIterable, Hashable, Sendable, Identifiable {
    case browser
    case tasks
    case schedules
    case wait
    case collab

    public var id: String { rawValue }

    /// Classifies a built-in host tool name into its functional MCP group.
    public static func group(forToolName name: String) -> VPBuiltinMcpGroup {
        if name.hasPrefix("veil_browser_") { return .browser }
        if name.hasPrefix("veil_task_") { return .tasks }
        if name.hasPrefix("veil_schedule_") { return .schedules }
        if name.hasPrefix("veil_wait_") { return .wait }
        return .collab
    }

    /// Filters a list of built-in tool names down to those belonging to `group`.
    public static func tools(in group: VPBuiltinMcpGroup, from allTools: [String]) -> [String] {
        allTools.filter { Self.group(forToolName: $0) == group }
    }
}
