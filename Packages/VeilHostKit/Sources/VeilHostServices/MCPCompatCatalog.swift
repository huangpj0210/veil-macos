import Foundation
import VeilProtocol

/// Resolved compatibility MCP entry ready for HostMCPServer token issuance.
struct CompatServerSpec: Sendable, Equatable {
    var id: String
    var name: String
    var compatID: String
    var options: [String: String]
    var secrets: [String: String]
}

/// Built-in zero-Node/npm compatibility MCP services hosted by `veild`.
enum MCPCompatCatalog {
    static let context7ID = "context7"
    static let figmaID = "figma"

    static let defaultContext7URL = "https://mcp.context7.com/mcp"
    static let defaultFigmaAPIBaseURL = "https://api.figma.com"
    static let defaultFigmaDesktopURL = "http://127.0.0.1:3845/mcp"

    /// Test-only upstream overrides injected into `HostMCPServer`.
    struct UpstreamOverrides: Sendable {
        var context7URL: String?
        var figmaAPIBaseURL: String?

        init(context7URL: String? = nil, figmaAPIBaseURL: String? = nil) {
            self.context7URL = context7URL
            self.figmaAPIBaseURL = figmaAPIBaseURL
        }
    }

    static let builtIn: [VPMcpCatalogEntry] = [
        .with {
            $0.compatID = context7ID
            $0.defaultName = context7ID
            $0.expectedTools = ["resolve-library-id", "query-docs"]
            $0.fields = [
                .with {
                    $0.key = "CONTEXT7_API_KEY"
                    $0.isSecret = true
                    $0.required = false
                }
            ]
        },
        .with {
            $0.compatID = figmaID
            $0.defaultName = figmaID
            $0.expectedTools = ["get_figma_data", "get_figma_screenshot", "download_figma_images"]
            $0.fields = [
                .with {
                    $0.key = "mode"
                    $0.isSecret = false
                    $0.required = true
                    $0.defaultValue = "api"
                    $0.choices = ["api", "desktop"]
                },
                .with {
                    $0.key = "FIGMA_API_KEY"
                    $0.isSecret = true
                    $0.required = true
                    $0.visibleWhenKey = "mode"
                    $0.visibleWhenValue = "api"
                },
                .with {
                    $0.key = "endpoint"
                    $0.isSecret = false
                    $0.required = false
                    $0.defaultValue = defaultFigmaDesktopURL
                    $0.visibleWhenKey = "mode"
                    $0.visibleWhenValue = "desktop"
                },
            ]
        },
    ]

    static func validate(compatID: String, options: [String: String], secretKeys: [String]) -> Bool {
        let secretSet = Set(secretKeys)
        guard secretSet.count == secretKeys.count else { return false }
        switch compatID {
        case context7ID:
            return options.isEmpty && secretSet.isSubset(of: ["CONTEXT7_API_KEY"])
        case figmaID:
            let mode = options["mode"] ?? "api"
            switch mode {
            case "api":
                guard Set(options.keys).isSubset(of: ["mode"]) else { return false }
                return secretSet == ["FIGMA_API_KEY"]
            case "desktop":
                guard Set(options.keys).isSubset(of: ["mode", "endpoint"]), secretSet.isEmpty else { return false }
                if let endpoint = options["endpoint"], !endpoint.isEmpty {
                    return isValidLoopbackHTTPURL(endpoint)
                }
                return true
            default:
                return false
            }
        default:
            return false
        }
    }

    static func isValidLoopbackHTTPURL(_ raw: String) -> Bool {
        guard !raw.contains("\0"), !raw.contains("\r"), !raw.contains("\n"),
              let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "http",
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              isLoopbackHost(components.host) else {
            return false
        }
        if let port = components.port, !(1...65535).contains(port) {
            return false
        }
        return true
    }

    static func isLoopbackHost(_ raw: String?, includeUnspecified: Bool = false) -> Bool {
        guard var host = raw?.lowercased(), !host.isEmpty else { return false }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || (includeUnspecified && host == "0.0.0.0") {
            return true
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let value = Int(part), (0...255).contains(value) else {
                return false
            }
            octets.append(value)
        }
        return octets[0] == 127
    }
}
