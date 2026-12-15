import Foundation
import Testing
@testable import VeilUI

@Suite struct MarkdownRemoteImageTests {
    @Test func extractsOnlyHTTPAndHTTPSImages() {
        let markdown = """
        Here is ![diagram](https://example.com/arch.png "Architecture") and
        ![local](file:///etc/passwd) and ![script](javascript:alert(1)) and
        ![inline](data:image/png;base64,AAAA) and ![http](http://localhost:8080/preview.jpg).
        """
        let extracted = MarkdownRemoteImages.extract(from: markdown)
        #expect(extracted.count == 2)
        #expect(extracted[0].alt == "diagram")
        #expect(extracted[0].url.absoluteString == "https://example.com/arch.png")
        #expect(extracted[1].alt == "http")
        #expect(extracted[1].url.absoluteString == "http://localhost:8080/preview.jpg")
    }
}
