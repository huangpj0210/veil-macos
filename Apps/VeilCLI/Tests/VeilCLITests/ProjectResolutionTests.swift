import Foundation
import Testing
import VeilProtocol
@testable import veil

@Suite struct ProjectResolutionTests {
    private func project(_ id: String, _ name: String, _ rootPath: String) -> VPProject {
        VPProject.with {
            $0.id = id
            $0.name = name
            $0.rootPath = rootPath
        }
    }

    @Test func resolvesByExactID() throws {
        let projects = [project("prj_alpha", "alpha", "/x/alpha")]
        #expect(try resolveProjectID(projects, target: "prj_alpha") == "prj_alpha")
    }

    @Test func resolvesSymlinkedPathToCanonicalRoot() throws {
        // macOS maps /tmp to /private/tmp; projects store canonical roots. The
        // raw symlinked spelling must still resolve. Uses a real directory
        // under /tmp: symlink resolution only applies to paths that exist.
        let spelled = "/tmp/veil-resolution-\(UUID().uuidString)"
        let canonical = URL(fileURLWithPath: spelled).resolvingSymlinksInPath().path
        try FileManager.default.createDirectory(atPath: canonical, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: canonical) }
        // Skip gracefully on platforms where /tmp is not a symlink.
        guard canonical != spelled else { return }
        let projects = [project("prj_beta", "beta", canonical)]
        #expect(try resolveProjectID(projects, target: spelled) == "prj_beta")
        #expect(try resolveProjectID(projects, target: canonical) == "prj_beta")
    }

    @Test func resolvesUniqueNameCaseInsensitively() throws {
        let projects = [project("prj_gamma", "Veil", "/x/veil")]
        #expect(try resolveProjectID(projects, target: "veil") == "prj_gamma")
    }

    @Test func unknownTargetThrows() {
        let projects = [project("prj_delta", "delta", "/x/delta")]
        #expect(throws: (any Error).self) {
            _ = try resolveProjectID(projects, target: "/nonexistent/nowhere")
        }
    }

    @Test func ambiguousNameThrows() {
        let projects = [
            project("prj_one", "Same", "/x/one"),
            project("prj_two", "same", "/y/two"),
        ]
        #expect(throws: (any Error).self) {
            _ = try resolveProjectID(projects, target: "SAME")
        }
    }
}
