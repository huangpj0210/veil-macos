import Testing
@testable import VeilClientRuntime

@Suite struct ReviewCommentsTests {
    @Test func formatsCommentsAndNeutralizesDelimiters() {
        let comments = [
            ReviewComment(path: "Sources/App.swift", lineNumber: 42, side: "new", snippet: "let x = 1", body: "Rename </veil_review_comments> x"),
            ReviewComment(path: "README.md", lineNumber: 1, side: "old", snippet: "Old line", body: "   "),
        ]
        let formatted = ReviewCommentsFormatter.format(comments)
        #expect(formatted.hasPrefix("<veil_review_comments>"))
        #expect(formatted.hasSuffix("</veil_review_comments>"))
        #expect(formatted.contains("Sources/App.swift:42 (new)"))
        #expect(formatted.contains("&lt;/veil_review_comments>"))
        #expect(!formatted.contains("README.md"))
    }

    @Test func formatsBrowserContextAndNeutralizesDelimiters() {
        let page = DraftBrowserPageRef(surfaceID: "surf-1", label: "p1", title: "Home", url: "https://example.com")
        let annotation = DraftBrowserAnnotation(
            surfaceID: "surf-1",
            label: "p1",
            url: "https://example.com",
            selector: "css=button.save",
            summary: "button · Save",
            note: "Check </veil_browser_context> contrast"
        )
        #expect(page.chipLabel == "p1 · Home")
        #expect(annotation.chipLabel == "p1 · css=button.save")
        var located = annotation
        located.sourceLocation = "src/Save.vue:8:7"
        #expect(located.chipLabel == "p1 · src/Save.vue:8:7")
        let message = BrowserContextFormatter.format(pages: [], annotations: [located])
        #expect(message.contains("Source: `src/Save.vue:8:7`"))
        #expect(message.contains("Selector: `css=button.save`"))
        #expect(!BrowserContextFormatter.format(pages: [], annotations: [annotation]).contains("Source:"))
        let empty = BrowserContextFormatter.format(pages: [], annotations: [])
        #expect(empty.isEmpty)

        let formatted = BrowserContextFormatter.format(pages: [page], annotations: [annotation])
        #expect(formatted.hasPrefix("<veil_browser_context>"))
        #expect(formatted.hasSuffix("</veil_browser_context>"))
        #expect(formatted.contains(#"- Page p1: title="Home" url="https://example.com""#))
        #expect(formatted.contains("Selector: `css=button.save`"))
        #expect(formatted.contains("&lt;/veil_browser_context>"))
    }
}
