import Foundation
import Testing
@testable import VeilClientRuntime

@Suite struct ReleaseCheckTests {
    @Test func onlyExplicitPublicRepositories() {
        for name in ["", "$(VEIL_RELEASE_REPOSITORY)", "https://invalid.example", "/repo", "user/", "org/..",
                     "org/other/repo", "org/repo?x", "name@host/repo", "org/%2F"] {
            #expect(ReleaseCheck(repository: name, installed: "1.0.0") == nil)
        }
        #expect(ReleaseCheck(repository: "example/test-app", installed: "nightly") == nil)
    }

    @Test func stableTagsOnlyAndReleaseLinkAlwaysUsesTheBundledRepository() throws {
        let source = try #require(ReleaseCheck(repository: "example/test-app", installed: "1.9.1"))
        func payload(_ tag: String, draft: Bool = false, prerelease: Bool = false) -> Data {
            Data(#"{"tag_name":"\#(tag)","draft":\#(draft),"prerelease":\#(prerelease),"html_url":"https://invalid.example"}"#.utf8)
        }
        #expect(try source.result(payload("v1.10.0")) == .available(version: "1.10.0",
            page: URL(string: "https://github.com/example/test-app/releases/tag/v1.10.0")!))
        #expect(try source.result(payload("1.9.1")) == .current)
        #expect(try source.result(payload("0.99.0")) == .current)
        for tag in ["", "v2.0.1-alpha", "../test", "1.2.3/other", "1.3", "1.2.03", "1.2.3?"] {
            #expect(throws: URLError.self) { try source.result(payload(tag)) }
        }
        #expect(throws: URLError.self) { try source.result(payload("2.0.0", prerelease: true)) }
        #expect(throws: URLError.self) { try source.result(payload("2.0.0", draft: true)) }
    }
}
