import Foundation
import VeilEngine
import VeilSurfaces

/// Native pure-Swift Figma REST API MCP engine (`veild` compatibility service).
/// Zero Node/npm dependency; keeps `FIGMA_API_KEY` inside the host process.
final class MCPCompatFigma: Sendable {
    private static let maxResponseBytes = 16 << 20
    private static let maxDistilledNodes = 400
    private static let maxDownloadNodes = 32
    private static let instructions = """
    Native Figma MCP service. Pass a Figma URL (`https://www.figma.com/design/...`) or `fileKey` + `nodeId` to `get_figma_data`, `get_figma_screenshot`, or `download_figma_images`.
    """

    private let apiToken: String
    private let baseURL: URL
    private let allowInsecureImageURLs: Bool
    private let session: URLSession

    init(apiToken: String, baseURL: URL = URL(string: MCPCompatCatalog.defaultFigmaAPIBaseURL)!,
         allowInsecureImageURLs: Bool = false) {
        self.apiToken = apiToken
        self.baseURL = baseURL
        self.allowInsecureImageURLs = allowInsecureImageURLs
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        if MCPCompatCatalog.isLoopbackHost(baseURL.host) {
            config.connectionProxyDictionary = [:]
        }
        self.session = URLSession(configuration: config, delegate: RejectMCPRedirects(), delegateQueue: nil)
    }

    func handle(message: JSON, thread: ThreadID?, workspacePath: String?) async -> JSON? {
        guard let method = message["method"]?.string else { return nil }
        guard let id = message["id"], !id.isNull else { return nil }
        switch method {
        case "initialize":
            guard await verifyToken() else {
                return HostMCPServer.error(id, -32001, "Figma API authentication failed")
            }
            let requested = message["params"]?["protocolVersion"]?.string ?? HostMCPServer.protocolVersions[0]
            let negotiated = HostMCPServer.protocolVersions.contains(requested) ? requested : HostMCPServer.protocolVersions[0]
            return HostMCPServer.result(id, [
                "protocolVersion": JSON(negotiated),
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "figma", "title": "Figma", "version": "1.0.0"],
                "instructions": JSON(Self.instructions),
            ])
        case "ping":
            return HostMCPServer.result(id, [:])
        case "tools/list":
            return HostMCPServer.result(id, ["tools": .array(Self.toolDefinitions)])
        case "tools/call":
            guard thread != nil else { return HostMCPServer.error(id, -32601, "method not found") }
            guard let name = message["params"]?["name"]?.string else {
                return HostMCPServer.error(id, -32602, "unknown tool")
            }
            let args = message["params"]?["arguments"] ?? [:]
            switch name {
            case "get_figma_data":
                return HostMCPServer.result(id, await callGetData(args))
            case "get_figma_screenshot":
                return HostMCPServer.result(id, await callGetScreenshot(args))
            case "download_figma_images":
                return HostMCPServer.result(id, await callDownloadImages(args, workspacePath: workspacePath))
            default:
                return HostMCPServer.error(id, -32602, "unknown tool")
            }
        default:
            return HostMCPServer.error(id, -32601, "method not found")
        }
    }

    // MARK: - Tool Schemas

    private static let toolDefinitions: [JSON] = [
        [
            "name": "get_figma_data",
            "description": "Fetch distilled Figma layout, auto-layout, typography, colors, and component hierarchy from a Figma URL or fileKey/nodeId.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "url": ["type": "string", "description": "Full Figma design/file/branch URL (optional if fileKey is provided)."],
                    "fileKey": ["type": "string", "description": "Figma file key (alphanumeric/underscore/hyphen)."],
                    "nodeId": ["type": "string", "description": "Target node ID (e.g. 12:34 or 12-34)."],
                    "depth": ["type": "integer", "description": "Maximum tree depth to request (1-10)."],
                ],
                "additionalProperties": false,
            ],
            "annotations": ["readOnlyHint": true, "openWorldHint": true],
        ],
        [
            "name": "get_figma_screenshot",
            "description": "Render a PNG screenshot of a specific Figma node via the Figma Images API and return it inline.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "url": ["type": "string", "description": "Full Figma URL containing fileKey and node-id."],
                    "fileKey": ["type": "string", "description": "Figma file key."],
                    "nodeId": ["type": "string", "description": "Target node ID (e.g. 12:34 or 12-34)."],
                    "scale": ["type": "number", "description": "PNG scale factor between 1 and 4 (default 2)."],
                ],
                "additionalProperties": false,
            ],
            "annotations": ["readOnlyHint": true, "openWorldHint": true],
        ],
        [
            "name": "download_figma_images",
            "description": "Export PNG or SVG image assets for Figma nodes and save them inside the current thread workspace.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "url": ["type": "string", "description": "Optional Figma URL used to infer fileKey."],
                    "fileKey": ["type": "string", "description": "Figma file key."],
                    "nodes": [
                        "type": "array",
                        "description": "List of nodes and output filenames.",
                        "items": [
                            "type": "object",
                            "properties": [
                                "nodeId": ["type": "string"],
                                "fileName": ["type": "string"],
                            ],
                            "required": ["nodeId", "fileName"],
                            "additionalProperties": false,
                        ],
                    ],
                    "localPath": ["type": "string", "description": "Workspace-relative destination folder (default '.')."],
                    "format": ["type": "string", "enum": ["png", "svg"], "description": "Export format: png or svg (default png)."],
                    "scale": ["type": "number", "description": "Scale factor for png exports between 1 and 4 (default 2)."],
                ],
                "required": ["nodes"],
                "additionalProperties": false,
            ],
            "annotations": ["readOnlyHint": false, "openWorldHint": true],
        ],
    ]

    // MARK: - API Calls & Target Parsing

    private func verifyToken() async -> Bool {
        guard let url = URL(string: "v1/me", relativeTo: baseURL) else { return false }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue(apiToken, forHTTPHeaderField: "X-Figma-Token")
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }

    private func fetchFigmaJSON(path: String, queryItems: [URLQueryItem] = [], timeout: TimeInterval = 30) async throws -> JSON {
        guard let relative = URL(string: path, relativeTo: baseURL),
              var components = URLComponents(url: relative, resolvingAgainstBaseURL: true) else {
            throw ToolFailure("Invalid Figma API URL")
        }
        if !queryItems.isEmpty { components.queryItems = queryItems }
        guard let url = components.url else { throw ToolFailure("Invalid Figma API query") }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue(apiToken, forHTTPHeaderField: "X-Figma-Token")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ToolFailure("Figma API did not return an HTTP response") }
        guard (200..<300).contains(http.statusCode) else {
            let bodySnippet = String(decoding: data.prefix(240), as: UTF8.self)
            throw ToolFailure("Figma API HTTP \(http.statusCode): \(bodySnippet)")
        }
        guard data.count <= Self.maxResponseBytes else { throw ToolFailure("Figma API response exceeded size limit") }
        return try JSON.parse(data)
    }

    private func downloadBytes(from rawURL: String) async throws -> Data {
        guard let url = URL(string: rawURL), let scheme = url.scheme?.lowercased(),
              scheme == "https" || (allowInsecureImageURLs && scheme == "http" && MCPCompatCatalog.isLoopbackHost(url.host)) else {
            throw ToolFailure("Rejected unsafe asset URL")
        }
        let (data, response) = try await session.data(for: URLRequest(url: url, timeoutInterval: 30))
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ToolFailure("Failed to download rendered Figma asset")
        }
        guard data.count <= Self.maxResponseBytes else { throw ToolFailure("Rendered Figma asset exceeded size limit") }
        return data
    }

    static func parseTarget(arguments: JSON) throws -> (fileKey: String, nodeId: String?) {
        var parsedKey: String?
        var parsedNode: String?
        if let rawURL = arguments["url"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty {
            guard let components = URLComponents(string: rawURL) else { throw ToolFailure("Invalid Figma URL") }
            let parts = components.path.split(separator: "/").map(String.init)
            if let branchIdx = parts.firstIndex(of: "branch"), branchIdx + 1 < parts.count {
                parsedKey = parts[branchIdx + 1]
            } else if let kindIdx = parts.firstIndex(where: { ["design", "file", "proto", "board"].contains($0) }),
                      kindIdx + 1 < parts.count {
                parsedKey = parts[kindIdx + 1]
            }
            if let rawNode = components.queryItems?.first(where: { $0.name == "node-id" })?.value {
                parsedNode = normalizeNodeID(rawNode)
            }
        }
        if let explicitKey = arguments["fileKey"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !explicitKey.isEmpty {
            parsedKey = explicitKey
        }
        if let explicitNode = arguments["nodeId"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !explicitNode.isEmpty {
            parsedNode = normalizeNodeID(explicitNode)
        }
        guard let fileKey = parsedKey, fileKey.wholeMatch(of: /[A-Za-z0-9_-]{1,128}/) != nil else {
            throw ToolFailure("Missing or invalid Figma fileKey (provide `url` or `fileKey`)")
        }
        return (fileKey, parsedNode)
    }

    private static func normalizeNodeID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.contains(":") ? trimmed : trimmed.replacingOccurrences(of: "-", with: ":")
        guard normalized.wholeMatch(of: /[A-Za-z0-9:_;,.-]{1,128}/) != nil else { return nil }
        return normalized
    }

    // MARK: - Tool Implementations

    private func callGetData(_ args: JSON) async -> JSON {
        do {
            let target = try Self.parseTarget(arguments: args)
            let rawDepth = args["depth"]?.int
            let depth = rawDepth.map { max(1, min(10, $0)) }
            let payload: JSON
            let rootNodes: [JSON]
            if let nodeId = target.nodeId {
                let d = depth ?? 5
                payload = try await fetchFigmaJSON(
                    path: "v1/files/\(target.fileKey)/nodes",
                    queryItems: [URLQueryItem(name: "ids", value: nodeId), URLQueryItem(name: "depth", value: String(d))]
                )
                let nodesMap = payload["nodes"]?.object ?? [:]
                rootNodes = nodesMap.keys.sorted().compactMap { nodesMap[$0]?["document"] }
            } else {
                let d = depth ?? 2
                payload = try await fetchFigmaJSON(
                    path: "v1/files/\(target.fileKey)",
                    queryItems: [URLQueryItem(name: "depth", value: String(d))]
                )
                rootNodes = [payload["document"]].compactMap { $0 }
            }
            var count = 0
            let distilledRoots = rootNodes.compactMap { Self.distillNode($0, count: &count) }
            var output: [String: JSON] = [
                "fileKey": JSON(target.fileKey),
                "name": payload["name"] ?? .null,
                "lastModified": payload["lastModified"] ?? .null,
                "nodes": .array(distilledRoots),
            ]
            if let nodeId = target.nodeId { output["nodeId"] = JSON(nodeId) }
            if count >= Self.maxDistilledNodes { output["truncated"] = true }
            return textOutcome(JSON.object(output).text)
        } catch {
            return textOutcome(error.localizedDescription, isError: true)
        }
    }

    private func callGetScreenshot(_ args: JSON) async -> JSON {
        do {
            let target = try Self.parseTarget(arguments: args)
            guard let nodeId = target.nodeId else {
                throw ToolFailure("Missing `nodeId` (provide a URL with `node-id=...` or explicit `nodeId`)")
            }
            let scale = max(1.0, min(4.0, args["scale"]?.double ?? 2.0))
            let payload = try await fetchFigmaJSON(
                path: "v1/images/\(target.fileKey)",
                queryItems: [
                    URLQueryItem(name: "ids", value: nodeId),
                    URLQueryItem(name: "format", value: "png"),
                    URLQueryItem(name: "scale", value: Self.formatScale(scale)),
                ]
            )
            let images = payload["images"]?.object ?? [:]
            guard let imageURL = images[nodeId]?.string ?? images.values.compactMap(\.string).first, !imageURL.isEmpty else {
                throw ToolFailure("Figma did not return a rendered image URL for node \(nodeId)")
            }
            let png = try await downloadBytes(from: imageURL)
            let summary = JSON.object([
                "fileKey": JSON(target.fileKey),
                "nodeId": JSON(nodeId),
                "scale": JSON(scale),
                "bytes": JSON(png.count),
            ]).text
            return [
                "content": .array([
                    ["type": "text", "text": JSON(summary)],
                    ["type": "image", "data": JSON(png.base64EncodedString()), "mimeType": "image/png"],
                ]),
                "isError": false,
            ]
        } catch {
            return textOutcome(error.localizedDescription, isError: true)
        }
    }

    private func callDownloadImages(_ args: JSON, workspacePath: String?) async -> JSON {
        do {
            guard let workspacePath, !workspacePath.isEmpty else {
                throw ToolFailure("Thread workspace is unavailable")
            }
            let workspaceRoot = URL(fileURLWithPath: workspacePath).resolvingSymlinksInPath().standardizedFileURL
            let target = try Self.parseTarget(arguments: args)
            guard let rawNodes = args["nodes"]?.array, !rawNodes.isEmpty else {
                throw ToolFailure("`nodes` must be a non-empty array")
            }
            guard rawNodes.count <= Self.maxDownloadNodes else {
                throw ToolFailure("Too many nodes requested (maximum \(Self.maxDownloadNodes) per call)")
            }
            let format = (args["format"]?.string?.lowercased() == "svg") ? "svg" : "png"
            let scale = max(1.0, min(4.0, args["scale"]?.double ?? 2.0))
            let relativeDir = args["localPath"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "."
            let destinationDir = try Self.resolveWorkspaceDirectory(relativeDir, inside: workspaceRoot)

            var requests: [(nodeId: String, fileName: String)] = []
            for entry in rawNodes {
                guard let rawID = entry["nodeId"]?.string, let nodeId = Self.normalizeNodeID(rawID),
                      let fileName = entry["fileName"]?.string, Self.isSafeFileName(fileName) else {
                    throw ToolFailure("Each item in `nodes` requires valid `nodeId` and safe `fileName`")
                }
                requests.append((nodeId, fileName))
            }

            var query = [
                URLQueryItem(name: "ids", value: requests.map(\.nodeId).joined(separator: ",")),
                URLQueryItem(name: "format", value: format),
            ]
            if format == "png" {
                query.append(URLQueryItem(name: "scale", value: Self.formatScale(scale)))
            }
            let payload = try await fetchFigmaJSON(path: "v1/images/\(target.fileKey)", queryItems: query)
            let images = payload["images"]?.object ?? [:]

            try FileManager.default.createDirectory(at: destinationDir, withIntermediateDirectories: true)
            var saved: [JSON] = []
            for item in requests {
                guard let assetURL = images[item.nodeId]?.string, !assetURL.isEmpty else {
                    throw ToolFailure("Figma returned no \(format) URL for node \(item.nodeId)")
                }
                let data = try await downloadBytes(from: assetURL)
                let fileURL = destinationDir.appendingPathComponent(item.fileName).standardizedFileURL
                let prefix = workspaceRoot.path.hasSuffix("/") ? workspaceRoot.path : workspaceRoot.path + "/"
                guard fileURL.path.hasPrefix(prefix) else { throw ToolFailure("Output path escapes workspace") }
                try data.write(to: fileURL, options: .atomic)
                let relPath = String(fileURL.path.dropFirst(prefix.count))
                saved.append(["nodeId": JSON(item.nodeId), "path": JSON(relPath), "bytes": JSON(data.count)])
            }
            return textOutcome(JSON.object(["fileKey": JSON(target.fileKey), "format": JSON(format), "saved": .array(saved)]).text)
        } catch {
            return textOutcome(error.localizedDescription, isError: true)
        }
    }

    // MARK: - Design Distillation & Path Guards

    private static func distillNode(_ node: JSON, count: inout Int) -> JSON? {
        guard count < maxDistilledNodes else { return nil }
        if node["visible"]?.bool == false { return nil }
        count += 1
        var out: [String: JSON] = [:]
        if let id = node["id"] { out["id"] = id }
        if let name = node["name"] { out["name"] = name }
        if let type = node["type"] { out["type"] = type }
        if let box = node["absoluteBoundingBox"] { out["bounds"] = box }
        if let componentId = node["componentId"] { out["componentId"] = componentId }
        if let characters = node["characters"] { out["characters"] = characters }
        if let opacity = node["opacity"]?.double, opacity < 1.0 { out["opacity"] = JSON(opacity) }
        if let radius = node["cornerRadius"] { out["cornerRadius"] = radius }
        if let radii = node["rectangleCornerRadii"] { out["cornerRadii"] = radii }

        let layoutKeys = ["layoutMode", "primaryAxisAlignItems", "counterAxisAlignItems",
                          "layoutSizingHorizontal", "layoutSizingVertical", "itemSpacing",
                          "counterAxisSpacing", "paddingTop", "paddingRight", "paddingBottom",
                          "paddingLeft", "layoutWrap"]
        var layout: [String: JSON] = [:]
        for key in layoutKeys {
            if let value = node[key], !value.isNull { layout[key] = value }
        }
        if !layout.isEmpty { out["layout"] = .object(layout) }

        if let style = node["style"]?.object {
            let styleKeys = ["fontFamily", "fontPostScriptName", "fontWeight", "fontSize",
                             "lineHeightPx", "letterSpacing", "textAlignHorizontal"]
            var textStyle: [String: JSON] = [:]
            for key in styleKeys {
                if let value = style[key], !value.isNull { textStyle[key] = value }
            }
            if !textStyle.isEmpty { out["textStyle"] = .object(textStyle) }
        }

        if let fills = distillPaints(node["fills"]) { out["fills"] = .array(fills) }
        if let strokes = distillPaints(node["strokes"]) {
            out["strokes"] = .array(strokes)
            if let weight = node["strokeWeight"] { out["strokeWeight"] = weight }
        }
        if let effects = node["effects"]?.array?.filter({ $0["visible"]?.bool != false }), !effects.isEmpty {
            out["effects"] = .array(effects.map { eff in
                var item: [String: JSON] = [:]
                if let t = eff["type"] { item["type"] = t }
                if let r = eff["radius"] { item["radius"] = r }
                if let c = eff["color"] { item["color"] = JSON(formatColor(c, opacity: 1.0)) }
                if let off = eff["offset"] { item["offset"] = off }
                return .object(item)
            })
        }

        if let children = node["children"]?.array, !children.isEmpty {
            var kept: [JSON] = []
            var omittedIDs: [JSON] = []
            for child in children {
                if let distilled = distillNode(child, count: &count) {
                    kept.append(distilled)
                } else if child["visible"]?.bool != false, let cid = child["id"] {
                    omittedIDs.append(cid)
                }
            }
            if !kept.isEmpty { out["children"] = .array(kept) }
            if !omittedIDs.isEmpty { out["truncatedChildIds"] = .array(omittedIDs) }
        }
        return .object(out)
    }

    private static func distillPaints(_ raw: JSON?) -> [JSON]? {
        guard let paints = raw?.array else { return nil }
        let visible = paints.filter { $0["visible"]?.bool != false }
        guard !visible.isEmpty else { return nil }
        return visible.map { paint in
            var item: [String: JSON] = [:]
            if let type = paint["type"] { item["type"] = type }
            let opacity = paint["opacity"]?.double ?? 1.0
            if let color = paint["color"] {
                item["color"] = JSON(formatColor(color, opacity: opacity))
            }
            if let imageRef = paint["imageRef"] { item["imageRef"] = imageRef }
            return .object(item)
        }
    }

    private static func formatColor(_ color: JSON, opacity: Double) -> String {
        let r = Int(((color["r"]?.double ?? 0) * 255).rounded().clamped(to: 0...255))
        let g = Int(((color["g"]?.double ?? 0) * 255).rounded().clamped(to: 0...255))
        let b = Int(((color["b"]?.double ?? 0) * 255).rounded().clamped(to: 0...255))
        let a = ((color["a"]?.double ?? 1.0) * opacity).clamped(to: 0...1)
        if a >= 0.999 {
            return String(format: "#%02X%02X%02X", r, g, b)
        }
        return String(format: "rgba(%d, %d, %d, %.3f)", r, g, b, a)
    }

    private static func formatScale(_ scale: Double) -> String {
        scale.rounded() == scale ? String(Int(scale)) : String(format: "%.2f", scale)
    }

    private static func isSafeFileName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }

    private static func resolveWorkspaceDirectory(_ raw: String, inside root: URL) throws -> URL {
        guard !raw.contains("\0"), !raw.hasPrefix("/") else {
            throw ToolFailure("`localPath` must be relative to the workspace")
        }
        let candidate = (raw.isEmpty || raw == ".") ? root : root.appendingPathComponent(raw, isDirectory: true).standardizedFileURL
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard candidate.path == root.path || candidate.path.hasPrefix(rootPrefix) else {
            throw ToolFailure("`localPath` escapes the workspace")
        }
        // Reject any pre-existing symlink ancestor below workspace root.
        var cursor = candidate
        while cursor.path != root.path && cursor.path.hasPrefix(rootPrefix) {
            if FileManager.default.fileExists(atPath: cursor.path) {
                guard cursor.resolvingSymlinksInPath().standardizedFileURL.path == cursor.path else {
                    throw ToolFailure("`localPath` traverses a symlink outside workspace")
                }
                break
            }
            cursor = cursor.deletingLastPathComponent()
        }
        return candidate
    }

    private func textOutcome(_ text: String, isError: Bool = false) -> JSON {
        ["content": .array([["type": "text", "text": JSON(text)]]), "isError": JSON(isError)]
    }

    private struct ToolFailure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
