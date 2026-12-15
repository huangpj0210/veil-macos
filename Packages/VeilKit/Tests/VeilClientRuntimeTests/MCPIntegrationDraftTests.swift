import Testing
import VeilClientRuntime
import VeilProtocol

struct MCPIntegrationDraftTests {
    private let figma = VPMcpCatalogEntry.with {
        $0.compatID = "figma"
        $0.defaultName = "figma"
        $0.fields = [
            .with { $0.key = "mode"; $0.required = true; $0.defaultValue = "api"; $0.choices = ["api", "desktop"] },
            .with {
                $0.key = "FIGMA_API_KEY"
                $0.isSecret = true
                $0.required = true
                $0.visibleWhenKey = "mode"
                $0.visibleWhenValue = "api"
            },
            .with {
                $0.key = "endpoint"
                $0.defaultValue = "http://127.0.0.1:3845/mcp"
                $0.visibleWhenKey = "mode"
                $0.visibleWhenValue = "desktop"
            },
        ]
    }

    @Test func figmaSendsOnlyTheSelectedModesFields() throws {
        var draft = MCPIntegrationDraft(entry: figma)
        #expect(draft.request() == nil)
        draft.secrets["FIGMA_API_KEY"] = "  "
        #expect(draft.request() == nil)
        draft.secrets["FIGMA_API_KEY"] = "test-value"
        let api = try #require(draft.request())
        #expect(api.server.compatOptions == ["mode": "api"])
        #expect(api.server.secretKeys == ["FIGMA_API_KEY"])
        #expect(api.secrets == ["FIGMA_API_KEY": "test-value"])
        #expect(try !api.server.jsonString().contains("test-value"))
        draft.options["mode"] = "desktop"
        let desktop = try #require(draft.request())
        #expect(desktop.server.compatOptions == ["mode": "desktop", "endpoint": "http://127.0.0.1:3845/mcp"])
        #expect(desktop.server.secretKeys.isEmpty)
        #expect(desktop.secrets.isEmpty)
    }

    @Test func editingDoesNotRequireOrRevealTheSavedToken() throws {
        let saved = VPMcpServer.with {
            $0.id = "existing"
            $0.name = "design"
            $0.compatID = "figma"
            $0.secretKeys = ["FIGMA_API_KEY"]
            $0.excludedInstances = ["other"]
            $0.projectOverrides = ["project": true]
        }
        var draft = MCPIntegrationDraft(entry: figma, existing: saved)
        #expect(draft.secrets.isEmpty)
        let edit = try #require(draft.request())
        #expect(edit.server == saved)
        #expect(edit.secrets.isEmpty)
        draft.options["mode"] = "desktop"
        #expect(!draft.keepsSavedKey("FIGMA_API_KEY"))
        #expect(draft.request()?.server.secretKeys == [])
    }

    @Test func context7KeyCanBeOmittedAddedOrCleared() throws {
        let entry = VPMcpCatalogEntry.with {
            $0.compatID = "context7"
            $0.defaultName = "context7"
            $0.fields = [.with { $0.key = "CONTEXT7_API_KEY"; $0.isSecret = true }]
        }
        var draft = MCPIntegrationDraft(entry: entry)
        #expect(draft.request()?.server.secretKeys == [])
        draft.secrets["CONTEXT7_API_KEY"] = "test-value"
        let saved = try #require(draft.request()?.server)
        var edit = MCPIntegrationDraft(entry: entry, existing: saved)
        #expect(edit.request()?.server.secretKeys == ["CONTEXT7_API_KEY"])
        edit.clearedKeys.insert("CONTEXT7_API_KEY")
        #expect(edit.request()?.server.secretKeys == [])
        #expect(edit.request()?.secrets.isEmpty == true)
    }
}
