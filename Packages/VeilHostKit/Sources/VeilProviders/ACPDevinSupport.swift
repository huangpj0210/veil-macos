import Foundation

/// Devin 3000.17.16 reports MCP arguments directly in rawInput. Its native
/// permission menu binds two distinct scopes to the tool and its server.
/// Fail closed if either scope changes. Never select a lasting grant.
enum ACPDevinSupport {
    static func teamToolApproval(call: JSONValue, options: [JSONValue], tools: Set<String>) -> JSONValue? {
        guard let id = call["toolCallId"]?.string,
              id.wholeMatch(of: /^mcp_call_tool:[0-9]+#[0-9a-f]{32}$/) != nil,
              call["kind"] == nil || call["kind"] == "other",
              !ACPMapping.hasExplicitShellCommandInput(call),
              ACPKiroSupport.mcpServerName(call) == nil, ACPKiroSupport.mcpToolID(call) == nil else { return nil }
        // A request with explicit routing metadata must pass the structured
        // ACP check instead. A menu cannot override a conflicting identity.
        let routing = ["ServerName", "ToolName", "serverName", "toolName", "server_name", "tool_name", "server", "tool"]
        for input in [call, call["rawInput"], call["args"]].compactMap({ $0 }) {
            guard !routing.contains(where: { input[$0] != nil }) else { return nil }
        }

        var menu: [String: JSONValue] = [:]
        for option in options {
            guard let key = option["optionId"]?.string, menu[key] == nil else { return nil }
            menu[key] = option
        }
        let server = McpEndpoint.serverName
        guard menu["allow_once"]?["kind"] == "allow_once",
              menu["allow_session"]?["kind"] == "allow_always",
              menu["allow_server_session"]?["kind"] == "allow_always",
              menu["allow_server_session"]?["name"]?.string == "Yes, allow calling all tools on the \(server) MCP server (this session)",
              let tool = tools.first(where: {
                  menu["allow_session"]?["name"]?.string == "Yes, allow calling \($0) on the \(server) MCP server (this session)"
              }),
              call["title"]?.string == "Calling \(tool) from \(server)" else { return nil }
        return menu["allow_once"]?["optionId"]
    }
}
