import Foundation
import Testing
import VeilClientRuntime

struct MCPImportTests {
    @Test func separatesSecretFieldsFromPublicMetadata() throws {
        let items = try MCPImport.parse(#"""
        {"mcpServers":{
          "docs":{"type":"http","url":"https://example.org/mcp","headers":{"Authorization":"Bearer local-test"}},
          "build":{"command":"runner","args":["--config","a file"],"env":{"PRIVATE":"local-test"}}
        }}
        """#)
        #expect(items.map(\.server.name) == ["build", "docs"])
        #expect(items[0].server.arguments == ["--config", "a file"])
        #expect(items[0].fields == ["PRIVATE": "local-test"])
        #expect(items[1].server.secretKeys == ["Authorization"])
        for item in items {
            #expect(try !item.server.jsonString().contains("local-test"))
        }
    }

    @Test func acceptsDirectEntriesAndCodexMaps() throws {
        #expect(try MCPImport.parse(#"{"command":"tool"}"#).first?.server.command == "tool")
        #expect(try MCPImport.parse(#"{"example":{"command":"tool"}}"#).first?.server.name == "example")
        #expect(try MCPImport.parse(#"{"name":{"command":"tool"}}"#).first?.server.name == "name")
        let json = #"{"mcp_servers":{"docs":{"url":"https://example.org","http_headers":{"X-Key":"sample"}}}}"#
        #expect(try MCPImport.parse(json).first?.fields == ["X-Key": "sample"])
    }

    @Test func rejectsAmbiguousAndLossyImports() {
        for json in [#"{}"#, #"{"type":"sse","url":"https://example.org"}"#, #"{"command":"runner","url":"https://example.org"}"#,
                     #"{"command":"runner","args":["a\nb"]}"#, #"{"url":"https://example.org","env":{"key":"value"}}"#,
                     #"{"command":"runner","headers":{"X":"value"}}"#, #"{"command":""}"#,
                     #"{"url":"file:///etc/passwd"}"#, #"{"command":"tool\nrm -rf /"}"#] {
            #expect(throws: (any Error).self) { try MCPImport.parse(json) }
        }
    }
}
