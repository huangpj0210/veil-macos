import Foundation

/// Functional domains that Veil's built-in host MCP tools are grouped into for
/// per-group, per-agent, and per-project enablement in the UI and host.
public enum VPBuiltinMcpGroup: String, CaseIterable, Hashable, Sendable, Identifiable {
    case browser
    case tasks
    case schedules
    case wait
    case collab
    case devices
    case team

    public var id: String { rawValue }

    /// Classifies a built-in host tool name into its functional MCP group.
    public static func group(forToolName name: String) -> VPBuiltinMcpGroup {
        if name.hasPrefix("veil_device_") { return .devices }
        if name.hasPrefix("veil_browser_") { return .browser }
        if name == "veil_stage_report" || name == "veil_delegate_task" || name.hasPrefix("veil_task_") || name.hasPrefix("veil_work_") { return .tasks }
        if name.hasPrefix("veil_schedule_") { return .schedules }
        if name.hasPrefix("veil_wait_") { return .wait }
        if name == "veil_member_ask" || name == "veil_memory_write" || name == "veil_rule_propose" { return .team }
        return .collab
    }

    /// Filters a list of built-in tool names down to those belonging to `group`.
    public static func tools(in group: VPBuiltinMcpGroup, from allTools: [String]) -> [String] {
        allTools.filter { Self.group(forToolName: $0) == group }
    }
}
