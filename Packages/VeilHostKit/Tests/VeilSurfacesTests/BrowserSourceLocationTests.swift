import Foundation
import Testing
@testable import VeilSurfaces

@Suite struct BrowserSourceLocationTests {
    @Test func limitsToLocalDevelopment() {
        for url in ["http://localhost:5173", "http://127.0.0.1", "https://[::1]/", "https://dev.localhost"] {
            #expect(BrowserSourceLocation.eligible(url))
        }
        for url in ["file:///src/App.vue", "http://localhost.example", "https://localhost@evil.test", "about:blank"] {
            #expect(!BrowserSourceLocation.eligible(url))
        }
    }

    @Test func verifiedRelativePathsOnly() throws {
        let manager = FileManager.default
        let temp = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: temp) }
        let root = temp.appendingPathComponent("project")
        try manager.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
        let file = "src/按钮.vue"
        try Data().write(to: root.appendingPathComponent(file))
        try Data().write(to: temp.appendingPathComponent("outside.tsx"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("escape.tsx"),
                                       withDestinationURL: temp.appendingPathComponent("outside.tsx"))
        for path in [file, "./" + file, "/" + file, root.path + "/" + file,
                     "/@fs" + root.path + "/" + file, "/@fs/" + root.path + "/" + file] {
            #expect(BrowserSourceLocation.resolve(path + ":4:0", workspace: root.path) == file + ":4:0")
        }
        for path in ["", "../outside.tsx:1", "escape.tsx:2", "src/../escape.tsx", "missing.vue:4",
                     temp.path + "/outside.tsx:1", "https://remote/src/按钮.vue:3", file + ":0:4", file + ":9:2:script",
                     file + ":5\n", file + ":1:-1", ".git/hook.js:4"] {
            #expect(BrowserSourceLocation.resolve(path, workspace: root.path) == nil)
        }
    }
}
