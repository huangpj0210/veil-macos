import VeilProtocol

/// A host catalog entry reserves a spot in the list, but only a saved server
/// can be enabled, tested or shared with an agent.
public enum MCPListItem: Identifiable, Equatable, Sendable {
    case builtin(VPBuiltinMcpGroup, VPBuiltinMcpPolicy)
    case pending(VPMcpCatalogEntry)
    case server(VPMcpServer, entry: VPMcpCatalogEntry?)

    public enum ID: Hashable, Sendable {
        case builtin(VPBuiltinMcpGroup)
        case pending(String)
        case server(String)
    }

    public var id: ID {
        switch self {
        case .builtin(let group, _): .builtin(group)
        case .pending(let entry): .pending(entry.compatID)
        case .server(let server, _): .server(server.id)
        }
    }

    public static func items(in library: VPAgentLibrary) -> [Self] {
        var items: [Self] = []
        if library.hasBuiltinMcp {
            for group in VPBuiltinMcpGroup.allCases {
                let policy = library.builtinPolicies.first { $0.groupID == group.rawValue } ?? .with {
                    $0.groupID = group.rawValue
                    $0.enabled = true
                }
                items.append(.builtin(group, policy))
            }
        }

        // Match by the integration ID, never the editable server name. Preserve
        // multiple saved configurations as well as services unknown to this host.
        let servers = Dictionary(grouping: library.servers, by: \.compatID)
        var listed = Set<String>()
        for entry in library.mcpCatalog where !entry.compatID.isEmpty && listed.insert(entry.compatID).inserted {
            if let configured = servers[entry.compatID] {
                items += configured.map { .server($0, entry: entry) }
            } else {
                items.append(.pending(entry))
            }
        }
        for server in library.servers where !listed.contains(server.compatID) {
            items.append(.server(server, entry: nil))
        }
        return items
    }
}
