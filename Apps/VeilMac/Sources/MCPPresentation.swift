import SwiftUI
import VeilProtocol

/// Keep the tool group shown to people separate from its persisted policy ID.
extension VPBuiltinMcpGroup {
    var artwork: ImageResource {
        switch self {
        case .browser: .mcpBrowser
        case .tasks: .mcpTasks
        case .schedules: .mcpSchedules
        case .wait: .mcpWait
        case .devices: .mcpBuiltin
        case .collab: .mcpCollab
        case .team: .mcpCollab
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .browser: "mcp.builtin.group.browser.title"
        case .tasks: "mcp.builtin.group.tasks.title"
        case .schedules: "mcp.builtin.group.schedules.title"
        case .wait: "mcp.builtin.group.wait.title"
        case .devices: "mcp.builtin.group.devices.title"
        case .collab: "mcp.builtin.group.collab.title"
        case .team: "mcp.builtin.group.team.title"
        }
    }

    var summary: LocalizedStringResource {
        switch self {
        case .browser: "mcp.builtin.group.browser.summary"
        case .tasks: "mcp.builtin.group.tasks.summary"
        case .schedules: "mcp.builtin.group.schedules.summary"
        case .wait: "mcp.builtin.group.wait.summary"
        case .devices: "mcp.builtin.group.devices.summary"
        case .collab: "mcp.builtin.group.collab.summary"
        case .team: "mcp.builtin.group.team.summary"
        }
    }

    var policyKey: LocalizedStringKey {
        switch self {
        case .browser: "mcp.builtin.group.browser.policy"
        case .tasks: "mcp.builtin.group.tasks.policy"
        case .schedules: "mcp.builtin.group.schedules.policy"
        case .wait: "mcp.builtin.group.wait.policy"
        case .devices: "mcp.builtin.group.devices.policy"
        case .collab: "mcp.builtin.group.collab.policy"
        case .team: "mcp.builtin.group.team.policy"
        }
    }
}

extension VPMcpCatalogEntry {
    var title: LocalizedStringResource {
        switch compatID {
        case "context7": "mcp.catalog.context7.title"
        case "figma": "mcp.catalog.figma.title"
        default: "mcp.catalog.unknown.title"
        }
    }

    var summary: LocalizedStringResource {
        switch compatID {
        case "context7": "mcp.catalog.context7.summary"
        case "figma": "mcp.catalog.figma.summary"
        default: "mcp.catalog.unknown.summary"
        }
    }

    func matches(_ query: String) -> Bool {
        let terms = [compatID, defaultName, String(localized: title), String(localized: summary)]
            + expectedTools + fields.map(\.key)
        return terms.contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

extension VPMcpServer {
    func displayName(entry: VPMcpCatalogEntry?) -> String {
        guard let entry, name == entry.defaultName else { return name }
        return String(localized: entry.title)
    }

    var artwork: ImageResource {
        if isCompat { return Self.integrationArtwork(compatID) }
        return isRemote ? .mcpHttp : .mcpStdio
    }

    static func integrationArtwork(_ id: String) -> ImageResource {
        switch id {
        case "context7": .mcpContext7
        case "figma": .mcpFigma
        default: .mcpBuiltin
        }
    }
}

struct MCPIcon: View {
    let artwork: ImageResource
    let size: CGFloat

    var body: some View {
        Image(artwork)
            .renderingMode(.original)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Display names are local to the client. Discovery, search and copying retain
/// the exact ID supplied by the server, including tools from a newer host.
struct BuiltinToolLabel {
    let title: String
    let summary: String

    private init(_ title: String.LocalizationValue, _ summary: String.LocalizationValue) {
        self.title = String(localized: title)
        self.summary = String(localized: summary)
    }

    static func matches(_ name: String, query: String) -> Bool {
        if name.localizedCaseInsensitiveContains(query) { return true }
        guard let label = byName[name] else { return false }
        return label.title.localizedCaseInsensitiveContains(query) || label.summary.localizedCaseInsensitiveContains(query)
    }

    static let byName: [String: Self] = [
        "veil_browser_open": .init("mcp.builtin.tool.open.title", "mcp.builtin.tool.open"),
        "veil_browser_navigate": .init("mcp.builtin.tool.navigate.title", "mcp.builtin.tool.navigate"),
        "veil_browser_pages": .init("mcp.builtin.tool.pages.title", "mcp.builtin.tool.pages"),
        "veil_browser_snapshot": .init("mcp.builtin.tool.snapshot.title", "mcp.builtin.tool.snapshot"),
        "veil_browser_act": .init("mcp.builtin.tool.act.title", "mcp.builtin.tool.act"),
        "veil_browser_screenshot": .init("mcp.builtin.tool.screenshot.title", "mcp.builtin.tool.screenshot"),
        "veil_browser_record": .init("mcp.builtin.tool.record.title", "mcp.builtin.tool.record"),
        "veil_browser_console": .init("mcp.builtin.tool.console.title", "mcp.builtin.tool.console"),
        "veil_browser_handoff": .init("mcp.builtin.tool.handoff.title", "mcp.builtin.tool.handoff"),
        "veil_browser_finish": .init("mcp.builtin.tool.finish.title", "mcp.builtin.tool.finish"),
        "veil_browser_query": .init("mcp.builtin.tool.query.title", "mcp.builtin.tool.query"),
        "veil_browser_inspect": .init("mcp.builtin.tool.inspect.title", "mcp.builtin.tool.inspect"),
        "veil_browser_viewport": .init("mcp.builtin.tool.viewport.title", "mcp.builtin.tool.viewport"),
        "veil_browser_present": .init("mcp.builtin.tool.present.title", "mcp.builtin.tool.present"),
        "veil_browser_clipboard": .init("mcp.builtin.tool.clipboard.title", "mcp.builtin.tool.clipboard"),
        "veil_browser_assets": .init("mcp.builtin.tool.assets.title", "mcp.builtin.tool.assets"),
        "veil_browser_read": .init("mcp.builtin.tool.read.title", "mcp.builtin.tool.read"),
        "veil_browser_webmcp": .init("mcp.builtin.tool.webmcp.title", "mcp.builtin.tool.webmcp"),
        "veil_browser_eval": .init("mcp.builtin.tool.eval.title", "mcp.builtin.tool.eval"),
        "veil_thread_read": .init("mcp.builtin.tool.thread_read.title", "mcp.builtin.tool.thread_read"),
        "veil_wait_start": .init("mcp.builtin.tool.wait_start.title", "mcp.builtin.tool.wait_start"),
        "veil_wait_list": .init("mcp.builtin.tool.wait_list.title", "mcp.builtin.tool.wait_list"),
        "veil_wait_cancel": .init("mcp.builtin.tool.wait_cancel.title", "mcp.builtin.tool.wait_cancel"),
        "veil_wait_transfer": .init("mcp.builtin.tool.wait_transfer.title", "mcp.builtin.tool.wait_transfer"),
        "veil_window_run": .init("mcp.builtin.tool.window_run.title", "mcp.builtin.tool.window_run"),
        "veil_share": .init("mcp.builtin.tool.share.title", "mcp.builtin.tool.share"),
        "veil_share_show": .init("mcp.builtin.tool.share_show.title", "mcp.builtin.tool.share_show"),
        "veil_device_list": .init("mcp.builtin.tool.device_list.title", "mcp.builtin.tool.device_list"),
        "veil_device_open": .init("mcp.builtin.tool.device_open.title", "mcp.builtin.tool.device_open"),
        "veil_device_screenshot": .init("mcp.builtin.tool.device_screenshot.title", "mcp.builtin.tool.device_screenshot"),
        "veil_device_snapshot": .init("mcp.builtin.tool.device_snapshot.title", "mcp.builtin.tool.device_snapshot"),
        "veil_device_logs": .init("mcp.builtin.tool.device_logs.title", "mcp.builtin.tool.device_logs"),
        "veil_device_input": .init("mcp.builtin.tool.device_input.title", "mcp.builtin.tool.device_input"),
        "veil_stage_report": .init("mcp.builtin.tool.stage_report.title", "mcp.builtin.tool.stage_report"),
        "veil_delegate_task": .init("mcp.builtin.tool.delegate_task.title", "mcp.builtin.tool.delegate_task"),
        "veil_task_status": .init("mcp.builtin.tool.task_status.title", "mcp.builtin.tool.task_status"),
        "veil_member_ask": .init("mcp.builtin.tool.member_ask.title", "mcp.builtin.tool.member_ask"),
        "veil_memory_write": .init("mcp.builtin.tool.memory_write.title", "mcp.builtin.tool.memory_write"),
        "veil_rule_propose": .init("mcp.builtin.tool.rule_propose.title", "mcp.builtin.tool.rule_propose"),
        "veil_work_create": .init("mcp.builtin.tool.task_create.title", "mcp.builtin.tool.task_create"),
        "veil_work_list": .init("mcp.builtin.tool.task_list.title", "mcp.builtin.tool.task_list"),
        "veil_work_update": .init("mcp.builtin.tool.task_update.title", "mcp.builtin.tool.task_update"),
        "veil_work_slots": .init("mcp.builtin.tool.task_slots.title", "mcp.builtin.tool.task_slots"),
        "veil_schedule_create": .init("mcp.builtin.tool.schedule_create.title", "mcp.builtin.tool.schedule_create"),
        "veil_schedule_list": .init("mcp.builtin.tool.schedule_list.title", "mcp.builtin.tool.schedule_list"),
        "veil_schedule_update": .init("mcp.builtin.tool.schedule_update.title", "mcp.builtin.tool.schedule_update"),
        "veil_schedule_delete": .init("mcp.builtin.tool.schedule_delete.title", "mcp.builtin.tool.schedule_delete"),
        "veil_secret_exec": .init("mcp.builtin.tool.secret_exec.title", "mcp.builtin.tool.secret_exec"),
    ]
}
