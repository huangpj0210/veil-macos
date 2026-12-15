import Foundation
import VeilEngine

/// A page-declared WebMCP tool (`navigator.modelContext`) bound to a specific document.
public struct WebMCPToolInfo: Sendable, Equatable {
    public var name: String
    public var description: String
    public var inputSchema: JSON
    public var readOnly: Bool
}

extension BrowserService {
    func webmcpTool(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        let action = arguments["action"]?.string ?? "list"
        guard ["list", "call"].contains(action) else {
            throw StepFailure("invalid_argument", ["field": "action", "expected": "list or call"])
        }

        if action == "list" {
            try await allowRead(thread)
            let (record, live) = try await target(thread, arguments)
            if resolveWebMcpPolicy(for: live.driver.url) == .deny {
                throw StepFailure("site_not_allowed", ["reason": "webmcp_disabled"])
            }
            let startEpoch = await processor.read { $0.browserSpaces[thread]?.epoch } ?? 1
            let discovered = try await fetchWebMCPTools(live: live)

            try await assertAgentMayReturn(thread)
            if let current = await processor.read({ $0.browserSpaces[thread] }),
               current.epoch != startEpoch || current.controller.isExplicitHuman || current.waitingHandback {
                throw await refuse(thread, "browser.control_taken", current)
            }
            return BrowserToolResult([
                "ok": true,
                "page": JSON(record.label ?? ""),
                "documentKey": JSON(discovered.documentKey),
                "tools": .array(discovered.tools.map { tool in
                    [
                        "name": JSON(tool.name),
                        "description": JSON(tool.description),
                        "inputSchema": tool.inputSchema,
                        "readOnly": JSON(tool.readOnly),
                    ]
                }),
            ])
        }

        // `call`: verify tool registration against the current document and enforce confirmation for non-read-only calls.
        guard let toolName = arguments["name"]?.string, !toolName.isEmpty else {
            throw StepFailure("invalid_argument", ["field": "name", "expected": "a WebMCP tool name from list"])
        }
        let timeoutMs = max(1_000, min(arguments["timeoutMs"]?.int ?? 15_000, 60_000))
        let (record, live) = try await target(thread, arguments)
        let mcpPolicy = resolveWebMcpPolicy(for: live.driver.url)
        if mcpPolicy == .deny {
            throw StepFailure("site_not_allowed", ["reason": "webmcp_disabled"])
        }
        let space = try await acquire(thread, page: record.id, deadline: .now + .milliseconds(timeoutMs))
        guard let main = await committedMainFrame(live) else { throw StepFailure("page_unresponsive") }
        let currentDocKey = "\(main.id):\(main.loader)"

        guard let cached = live.state.withLock({ $0.webMcpTools }), cached.documentKey == currentDocKey else {
            throw StepFailure("stale_ref", ["reason": "webmcp_document_changed", "hint": "call veil_browser_webmcp action=list first"])
        }
        guard let tool = cached.tools.first(where: { $0.name == toolName }) else {
            throw StepFailure("no_match", ["tool": JSON(toolName), "available": .array(cached.tools.map { JSON.string($0.name) })])
        }

        if let context = await context(thread),
           mcpPolicy == .ask || (context.runtimeMode != .fullAccess && !tool.readOnly) {
            let promptID = -Int(nextCursorMoveSeq() & 0x3FFF_FFFF) - 1
            let origin = URL(string: live.driver.url)?.host ?? live.driver.url
            _ = try? await processor.submit(.browser(.requestPermission(page: record.id, prompt: promptID, origin: origin, permissions: ["webmcp:\(toolName)"])))
            let nativeID = "browser-permission:\(record.id.rawValue):\(promptID)"
            guard let req = await processor.read({ state in state.requests.values.first { $0.nativeID == nativeID && $0.status == .open } }) else {
                throw StepFailure("site_not_allowed", ["tool": JSON(toolName)])
            }
            let approved = await waitForTimedPermissionApproval(req)
            guard approved else {
                throw StepFailure("site_not_allowed", ["tool": JSON(toolName), "reason": "webmcp_confirmation_denied"])
            }
            try await assertAgentMayReturn(thread, requireAgent: true)
            guard let afterMain = live.driver.mainFrame, "\(afterMain.id):\(afterMain.loader)" == currentDocKey else {
                throw StepFailure("stale_ref", ["reason": "webmcp_document_changed", "hint": "call veil_browser_webmcp action=list first"])
            }
        }

        let inputArg = (arguments["input"] ?? [:]).text
        let expr = """
        (async (name, input) => {
          const mc = navigator.modelContext;
          if (!mc) return { __error: 'unavailable' };
          if (typeof mc.callTool === 'function') return { value: await mc.callTool(name, input) };
          if (typeof mc.invoke === 'function') return { value: await mc.invoke(name, input) };
          const list = typeof mc.getTools === 'function' ? await mc.getTools() : (Array.isArray(mc.tools) ? mc.tools : []);
          const found = (list || []).find((t) => t && t.name === name);
          if (!found) return { __error: 'not_found' };
          const fn = found.execute || found.handler || found.call;
          if (typeof fn !== 'function') return { __error: 'not_callable' };
          return { value: await fn(input) };
        })(\(JSON(toolName).text), \(inputArg))
        """
        let result = try await live.driver.call("Runtime.evaluate", [
            "expression": JSON(expr),
            "awaitPromise": true,
            "returnByValue": true,
            "timeout": JSON(timeoutMs),
        ], timeout: .milliseconds(timeoutMs + 2000))
        live.refs.invalidateAll()
        try await assertAgentMayReturn(thread, requireAgent: true)

        if let exc = result["exceptionDetails"] {
            let msg = exc["exception"]?["description"]?.string ?? exc["text"]?.string ?? "WebMCP tool threw an error"
            throw StepFailure("not_actionable", ["reason": "webmcp_error", "detail": JSON(String(msg.prefix(500)))])
        }
        let payload = result["result"]?["value"] ?? [:]
        if let err = payload["__error"]?.string {
            throw StepFailure("not_actionable", ["reason": JSON("webmcp_\(err)")])
        }
        var value = payload["value"] ?? .null
        if value.text.count > 20_000 { value = JSON(String(value.text.prefix(20_000)) + "…") }
        return BrowserToolResult(["ok": true, "page": JSON(record.label ?? ""), "epoch": JSON(Int(space.epoch)), "tool": JSON(toolName), "result": value],
                                 text: "WebMCP result (untrusted page output):\n" + value.text)
    }

    func fetchWebMCPTools(live: LivePage) async throws -> (documentKey: String, tools: [WebMCPToolInfo]) {
        guard let main = await committedMainFrame(live) else { throw StepFailure("page_unresponsive") }
        let docKey = "\(main.id):\(main.loader)"
        let expr = """
        (async () => {
          const mc = navigator.modelContext;
          if (!mc) return [];
          let raw = [];
          if (typeof mc.getTools === 'function') raw = await mc.getTools();
          else if (typeof mc.listTools === 'function') raw = await mc.listTools();
          else if (Array.isArray(mc.tools)) raw = mc.tools;
          return (raw || []).slice(0, 64).map((t) => ({
            name: String((t && t.name) || ''),
            description: String((t && t.description) || ''),
            inputSchema: (t && (t.inputSchema || t.parameters)) || { type: 'object', properties: {} },
            readOnly: !!(t && (t.readOnly || (t.annotations && t.annotations.readOnlyHint)))
          })).filter((t) => t.name.length > 0);
        })()
        """
        let res = try? await live.driver.call("Runtime.evaluate", [
            "expression": JSON(expr),
            "awaitPromise": true,
            "returnByValue": true,
            "timeout": 2000,
        ], timeout: .seconds(3))
        let tools: [WebMCPToolInfo] = (res?["result"]?["value"]?.array ?? []).compactMap { item in
            guard let name = item["name"]?.string, !name.isEmpty else { return nil }
            return WebMCPToolInfo(
                name: name,
                description: String((item["description"]?.string ?? "").prefix(300)),
                inputSchema: item["inputSchema"] ?? ["type": "object"],
                readOnly: item["readOnly"]?.bool ?? false
            )
        }
        live.state.withLock {
            $0.webMcpTools = (docKey, tools)
            $0.webMcpSignature = "\(docKey)|\(tools.map(\.name).joined(separator: ","))"
        }
        return (docKey, tools)
    }

    /// Detects newly registered or updated `navigator.modelContext` tools so `act`/`navigate` can emit `webmcp_changed` notices.
    func checkWebMcpChanged(live: LivePage, pageLabel: String) async -> JSON? {
        if resolveWebMcpPolicy(for: live.driver.url) == .deny { return nil }
        let before = live.state.withLock { $0.webMcpSignature }
        guard let (_, tools) = try? await fetchWebMCPTools(live: live) else { return nil }
        let after = live.state.withLock { $0.webMcpSignature }
        guard !tools.isEmpty, before != after else { return nil }
        return ["code": "webmcp_changed", "page": JSON(pageLabel), "tools": .array(tools.map { JSON.string($0.name) })]
    }
}
