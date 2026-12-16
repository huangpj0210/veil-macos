import Foundation
import Testing
@testable import VeilClientRuntime

@Suite struct ReleaseCheckTests {
    @Test func onlyExplicitPublicRepositories() {
        for name in ["", "$(VEIL_RELEASE_REPOSITORY)", "https://invalid.example", "/repo", "user/", "org/..",
                     "org/other/repo", "org/repo?x", "name@host/repo", "org/%2F"] {
            #expect(ReleaseCheck(repository: name, installed: "1.0.0", architecture: "arm64") == nil)
        }
        #expect(ReleaseCheck(repository: "example/test-app", installed: "nightly", architecture: "arm64") == nil)
    }

    @Test func feedsFollowInstalledArchitecture() throws {
        for arch in ["arm64", "x86_64"] {
            let source = try #require(ReleaseCheck(repository: "example/test-app", installed: "0.1.0", architecture: arch))
            #expect(source.feed.absoluteString == "https://github.com/example/test-app/releases/latest/download/appcast-\(arch).xml")
        }
        #expect(ReleaseCheck(repository: "example/test-app", installed: "0.1.0", architecture: "../bad") == nil)
    }
}
