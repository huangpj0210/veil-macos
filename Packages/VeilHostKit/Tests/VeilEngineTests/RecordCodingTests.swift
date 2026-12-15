import Foundation
import Testing
@testable import VeilEngine

@Suite struct RecordCodingTests {
    @Test func requestRoundTripsAndRequiresCurrentFields() throws {
        let record = RequestRecord(id: RequestID("req_01"), threadID: ThreadID("thr_01"),
                                   presentThreadID: ThreadID("thr_01"), nativeID: "native",
                                   kind: .commandApproval, risk: .low, status: .open, createdAt: Date())
        let data = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(RequestRecord.self, from: data) == record)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "autoApproveAfterGuardrails")
        let incomplete = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(RequestRecord.self, from: incomplete) }
    }

    @Test func browserPageRoundTripsAndRequiresCurrentFields() throws {
        let page = BrowserPageRecord(id: SurfaceID("srf_01"), threadID: nil, origin: .user,
                                     url: "https://example.invalid", createdAt: Date(), updatedAt: Date())
        let data = try JSONEncoder().encode(page)
        #expect(try JSONDecoder().decode(BrowserPageRecord.self, from: data) == page)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "incognito")
        let incomplete = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(BrowserPageRecord.self, from: incomplete) }
    }
}
