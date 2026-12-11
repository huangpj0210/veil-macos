import Testing
@testable import VeilUI

@Suite struct ShareCardParserTests {
    @Test func decodesSynthesizedSwiftEnumBlocksAndDropsUnsafeKinds() {
        let json = """
        [
          {"markdown":{"text":"Review summary"}},
          {"metrics":{"columns":2,"items":[{"label":"Tests","value":"128","delta":"+12","tone":"positive"}]}},
          {"choices":{"id":"arch","prompt":"Strategy?","options":["A","B"],"multiSelect":false}},
          {"yesNo":{"id":"ship","prompt":"Deploy now?","yesLabel":"Ship","noLabel":"Hold"}},
          {"attachment":{"path":"/tmp/report.txt","mediaType":"text/plain","caption":"Full log"}},
          {"localhostPreview":{"port":3000,"path":"/dashboard","title":"App Preview"}},
          {"html":{"body":"<script>alert(1)</script>"}},
          {"script":{"code":"evil()"}}
        ]
        """
        let blocks = ShareCardParser.decodeBlocks(from: json)
        #expect(blocks.count == 6)
        #expect(blocks[0] == .markdown(text: "Review summary"))
        #expect(blocks[1] == .metrics(columns: 2, items: [.init(label: "Tests", value: "128", delta: "+12", tone: .positive)]))
        #expect(blocks[2] == .choices(id: "arch", prompt: "Strategy?", options: ["A", "B"], multiSelect: false))
        #expect(blocks[3] == .yesNo(id: "ship", prompt: "Deploy now?", yesLabel: "Ship", noLabel: "Hold"))
        #expect(blocks[4] == .attachment(path: "/tmp/report.txt", mediaType: "text/plain", caption: "Full log"))
        #expect(blocks[5] == .localhostPreview(port: 3000, path: "/dashboard", title: "App Preview"))
    }

    @Test func decodesExplicitTypeSnakeCaseBlocksAndRejectsInvalidJSON() {
        let json = """
        [
          {"type":"yes_no","id":"ok","prompt":"Proceed?","yes_label":"Go","no_label":"Stop"},
          {"type":"localhost_preview","port":8080,"path":"/health"},
          {"type":"localhost_preview","port":99999}
        ]
        """
        let blocks = ShareCardParser.decodeBlocks(from: json)
        #expect(blocks == [
            .yesNo(id: "ok", prompt: "Proceed?", yesLabel: "Go", noLabel: "Stop"),
            .localhostPreview(port: 8080, path: "/health", title: nil),
        ])
        #expect(ShareCardParser.decodeBlocks(from: "not json").isEmpty)
    }
}
