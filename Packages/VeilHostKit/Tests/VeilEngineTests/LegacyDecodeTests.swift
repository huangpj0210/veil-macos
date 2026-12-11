import Foundation
import Testing
@testable import VeilEngine

@Suite struct LegacyDecodeTests {
    @Test func requestRecordDefaultsMissingGuardrailAndMcpFields() throws {
        let json = """
        {
          "createdAt": 755600000.0,
          "id": "req_01",
          "kind": "commandApproval",
          "nativeID": "native-1",
          "options": [],
          "paths": [],
          "presentThreadID": "thr_01",
          "questions": [],
          "risk": "low",
          "status": "resolved",
          "threadID": "thr_01"
        }
        """
        let record = try JSONDecoder().decode(RequestRecord.self, from: Data(json.utf8))
        #expect(record.id == RequestID("req_01"))
        #expect(record.autoApproveAfterGuardrails == false)
        #expect(record.builtinVeilMCP == false)
    }

    @Test func browserPageRecordDefaultsMissingEphemeralField() throws {
        let json = """
        {
          "createdAt": 755600000.0,
          "humanTouched": false,
          "id": "srf_01",
          "origin": "agent",
          "status": "open",
          "title": "Example",
          "updatedAt": 755600000.0,
          "url": "https://example.com"
        }
        """
        let record = try JSONDecoder().decode(BrowserPageRecord.self, from: Data(json.utf8))
        #expect(record.id == SurfaceID("srf_01"))
        #expect(record.ephemeral == false)
        #expect(record.humanTouched == false)
        #expect(record.title == "Example")
    }
}
