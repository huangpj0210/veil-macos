import Testing
import VeilClientRuntime
import VeilProtocol

struct MCPListItemTests {
    private let context7 = VPMcpCatalogEntry.with { $0.compatID = "context7" }
    private let figma = VPMcpCatalogEntry.with { $0.compatID = "figma" }

    @Test func showsPendingIntegrationsAfterToolGroupsWithoutCreatingServers() {
        var library = VPAgentLibrary()
        library.builtinMcp.name = "veil"
        library.builtinPolicies = [.with { $0.groupID = "tasks"; $0.enabled = false }]
        library.mcpCatalog = [context7, figma, context7]
        let items = MCPListItem.items(in: library)
        #expect(items.map(\.id) == VPBuiltinMcpGroup.allCases.map { .builtin($0) } + [.pending("context7"), .pending("figma")])
        #expect(items.contains(.builtin(.tasks, library.builtinPolicies[0])))
        #expect(library.servers.isEmpty)
    }

    @Test func saveAndRemoveReplaceOnlyTheMatchingSlot() {
        let saved = VPMcpServer.with { $0.id = "id"; $0.compatID = "figma"; $0.name = "design"; $0.enabled = false }
        let custom = VPMcpServer.with { $0.id = "external"; $0.name = "context7"; $0.command = "tool" }
        var library = VPAgentLibrary()
        library.mcpCatalog = [context7, figma]
        library.servers = [custom, saved]
        #expect(MCPListItem.items(in: library) == [.pending(context7), .server(saved, entry: figma), .server(custom, entry: nil)])
        library.servers.removeLast()
        #expect(MCPListItem.items(in: library) == [.pending(context7), .pending(figma), .server(custom, entry: nil)])
    }

    @Test func keepsEverySavedConfigurationEvenWhenTheCatalogChanges() {
        var library = VPAgentLibrary()
        library.servers = [
            .with { $0.id = "one"; $0.compatID = "figma" },
            .with { $0.id = "other"; $0.compatID = "future" },
            .with { $0.id = "two"; $0.compatID = "figma" },
        ]
        #expect(MCPListItem.items(in: library).map(\.id) == [.server("one"), .server("other"), .server("two")])
        library.mcpCatalog = [figma]
        #expect(MCPListItem.items(in: library).map(\.id) == [.server("one"), .server("two"), .server("other")])
    }
}
