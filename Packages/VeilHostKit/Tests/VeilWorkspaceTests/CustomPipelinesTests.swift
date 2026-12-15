import Foundation
import Testing
@testable import VeilWorkspace

@Suite("Custom pipelines loader (MA-45)")
struct CustomPipelinesTests {
    @Test func loadsValidPipelinesSortedAndSkipsInvalidEntries() throws {
        let fm = FileManager.default
        let root = NSTemporaryDirectory() + "veil-pipelines-\(UUID().uuidString)"
        let outside = NSTemporaryDirectory() + "veil-pipelines-outside-\(UUID().uuidString).json"
        defer {
            try? fm.removeItem(atPath: root)
            try? fm.removeItem(atPath: outside)
        }

        let pipelinesDir = (root as NSString).appendingPathComponent(".veil/pipelines")
        try fm.createDirectory(atPath: pipelinesDir, withIntermediateDirectories: true)

        try Data("""
        {"id":"release-cut","name":"Release Cut","description":"Verify and tag","stages":["plan","code","verify"],"verifyCommand":"make test"}
        """.utf8).write(to: URL(fileURLWithPath: (pipelinesDir as NSString).appendingPathComponent("b-release.json")))

        try Data("""
        {"id":"audit-pass","name":"Audit Pass","stages":["review","verify"]}
        """.utf8).write(to: URL(fileURLWithPath: (pipelinesDir as NSString).appendingPathComponent("a-audit.json")))

        // Invalid: empty stages and broken JSON
        try Data("""
        {"id":"empty","name":"Empty","stages":[]}
        """.utf8).write(to: URL(fileURLWithPath: (pipelinesDir as NSString).appendingPathComponent("empty.json")))
        try Data("{not valid json".utf8).write(to: URL(fileURLWithPath: (pipelinesDir as NSString).appendingPathComponent("broken.json")))

        // Traversal symlink outside root must be rejected
        try Data("""
        {"id":"escape","name":"Escape","stages":["code"]}
        """.utf8).write(to: URL(fileURLWithPath: outside))
        try fm.createSymbolicLink(
            atPath: (pipelinesDir as NSString).appendingPathComponent("escape.json"),
            withDestinationPath: outside
        )

        let loaded = CustomPipelineLoader.loadAll(projectRoot: root)
        #expect(loaded.map(\.id) == ["audit-pass", "release-cut"])
        #expect(loaded[1].verifyCommand == "make test")
        #expect(loaded[0].stages == ["review", "verify"])
    }

    @Test func returnsEmptyWhenDirectoryMissing() {
        let missing = NSTemporaryDirectory() + "veil-pipelines-missing-\(UUID().uuidString)"
        #expect(CustomPipelineLoader.loadAll(projectRoot: missing).isEmpty)
    }
}
