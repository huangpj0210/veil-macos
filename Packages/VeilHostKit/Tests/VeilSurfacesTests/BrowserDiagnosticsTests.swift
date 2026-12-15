import Foundation
import Testing
@testable import VeilSurfaces

@Suite("Browser diagnostics (BRW-09)")
struct BrowserDiagnosticsTests {
    @Test func diagnosticKindAndFieldsConstructCleanly() {
        let entry = Diagnostic(
            seq: 12,
            kind: .network,
            level: "error",
            text: "HTTP 502",
            method: "GET",
            url: "https://example.com/api",
            status: 502,
            timestampMs: 1_800_000_000_000
        )
        #expect(entry.seq == 12)
        #expect(entry.kind == .network)
        #expect(entry.status == 502)
        #expect(entry.method == "GET")
    }
}
