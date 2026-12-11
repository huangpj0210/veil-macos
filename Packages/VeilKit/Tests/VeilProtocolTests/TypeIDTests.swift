import Foundation
import Testing
@testable import VeilProtocol

@Suite struct TypeIDTests {
    @Test func shapeAndPrefix() {
        let id = TypeID.make("thr")
        #expect(id.hasPrefix("thr_"))
        #expect(id.count == 4 + 26)
        #expect(TypeID.isValid(id, prefix: "thr"))
        #expect(!TypeID.isValid(id, prefix: "trn"))
        #expect(!TypeID.isValid("thr_" + String(repeating: "z", count: 26), prefix: "thr"))
        #expect(!TypeID.isValid("thr_short", prefix: "thr"))
        #expect(!TypeID.isValid("thr_01jf3q6z9ve2s8x4tqk5m7c0bU", prefix: "thr"))
    }

    @Test func idsSortInCreationOrderEvenWithinOneMillisecond() {
        let instant = Date(timeIntervalSince1970: 1_765_000_000.123)
        let ids = (0..<5000).map { _ in TypeID.make("evt", now: instant) }
        #expect(ids == ids.sorted())
        #expect(Set(ids).count == ids.count)
    }

    @Test func clockGoingBackwardsStaysMonotonic() {
        let later = TypeID.make("cmd", now: Date(timeIntervalSince1970: 1_900_000_000))
        let earlier = TypeID.make("cmd", now: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(earlier > later)
    }

    @Test func embedsTimestamp() {
        let instant = Date(timeIntervalSince1970: 2_000_000_000.5)
        let id = TypeID.make("prj", now: instant)
        let millis = try! #require(TypeID.timestampMillis(of: id))
        #expect(millis >= 2_000_000_000_500)
        #expect(millis < 2_000_000_000_500 + 1000)
    }

    @Test func encodingMatchesTypeIDSpecVector() {
        // From the TypeID specification: 0188bac7-4afa-78aa-bc3b-bd1eef28d881.
        let bytes: [UInt8] = [0x01, 0x88, 0xba, 0xc7, 0x4a, 0xfa, 0x78, 0xaa, 0xbc, 0x3b, 0xbd, 0x1e, 0xef, 0x28, 0xd8, 0x81]
        #expect(TypeID.encode(bytes) == "01h2xcejqtf2nbrexx3vqjhp41")
        #expect(TypeID.encode([UInt8](repeating: 0, count: 16)) == String(repeating: "0", count: 26))
        #expect(TypeID.encode([UInt8](repeating: 0xFF, count: 16)) == "7" + String(repeating: "z", count: 25))
    }

    @Test func versionAndVariantBits() {
        let bytes = TypeID.uuidV7(now: Date())
        #expect(bytes[6] >> 4 == 0x7)
        #expect(bytes[8] >> 6 == 0b10)
    }
}
