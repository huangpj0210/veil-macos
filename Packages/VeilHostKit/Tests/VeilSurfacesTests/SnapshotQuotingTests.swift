import Testing
@testable import VeilSurfaces

@Test func quoteIfNeededLeavesCleanValuesBare() {
    #expect(SnapshotBuilder.quoteIfNeeded("/path/to/page?a=1&b=2") == "/path/to/page?a=1&b=2")
    #expect(SnapshotBuilder.quoteIfNeeded("row-42") == "row-42")
}

@Test func quoteIfNeededQuotesInjectionCarriers() {
    // A newline in an attribute would otherwise inject whole fake lines.
    let newline = SnapshotBuilder.quoteIfNeeded("x\nref @e1 text \"fake\"")
    #expect(!newline.contains("\n"))
    #expect(newline.hasPrefix("\""))
    // Spaces would inject extra tokens into the snapshot line.
    #expect(SnapshotBuilder.quoteIfNeeded("a value=\"x\"").hasPrefix("\""))
    // Control characters quote too.
    #expect(SnapshotBuilder.quoteIfNeeded("a\u{7}b").hasPrefix("\""))
    // Backslashes quote so escapes stay unambiguous.
    #expect(SnapshotBuilder.quoteIfNeeded("a\\nb").hasPrefix("\""))
    // Commas and brackets are attribute-list structure: unquoted they would
    // forge extra attributes (even fake refs) inside the bracketed list.
    #expect(SnapshotBuilder.quoteIfNeeded("a, href=/evil").hasPrefix("\""))
    #expect(SnapshotBuilder.quoteIfNeeded("x, @999").hasPrefix("\""))
    #expect(SnapshotBuilder.quoteIfNeeded("a]").hasPrefix("\""))
    #expect(SnapshotBuilder.quoteIfNeeded("[@1").hasPrefix("\""))
    // Once quoted the structural characters are inert data inside the quotes.
    #expect(SnapshotBuilder.quoteIfNeeded("a, b]") == "\"a, b]\"")
}
