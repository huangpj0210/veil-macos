import Foundation
import Testing
@testable import VeilProtocol

@Suite struct FrameCodecTests {
    private func request(_ id: UInt64, payloadSize: Int = 3) -> VPFrame {
        .with {
            $0.request = .with {
                $0.id = id
                $0.op = VPOperation.turnSend.rawValue
                $0.payload = Data(repeating: 7, count: payloadSize)
                $0.commandID = "cmd_x"
            }
        }
    }

    @Test func roundTripsAcrossArbitraryChunkBoundaries() throws {
        let frames = (1...20).map { request(UInt64($0), payloadSize: $0 * 37) }
        var wire = Data()
        for frame in frames { wire.append(try FrameCodec.encode(frame)) }

        for chunkSize in [1, 2, 3, 7, 64, 4096] {
            var decoder = FrameDecoder()
            var decoded: [VPFrame] = []
            var offset = 0
            while offset < wire.count {
                let end = min(offset + chunkSize, wire.count)
                decoder.append(wire.subdata(in: offset..<end))
                while let frame = try decoder.next() { decoded.append(frame) }
                offset = end
            }
            #expect(decoded == frames)
            #expect(decoder.bufferedByteCount == 0)
        }
    }

    @Test func rejectsOversizedFrameBeforeBufferingTheBody() throws {
        var decoder = FrameDecoder(maxFrameBytes: 16)
        decoder.append(Data([0x00, 0x00, 0x10, 0x00]))
        #expect(throws: FrameCodec.Failure.frameTooLarge(4096)) { try decoder.next() }
    }

    @Test func rejectsMalformedBody() throws {
        var decoder = FrameDecoder()
        decoder.append(Data([0x00, 0x00, 0x00, 0x02, 0xFF, 0xFF]))
        #expect(throws: FrameCodec.Failure.malformed) { try decoder.next() }
    }

    @Test func rejectsOversizedEncodeBeforeWriting() {
        let oversized = request(1, payloadSize: 128)
        #expect(throws: FrameCodec.Failure.self) {
            _ = try FrameCodec.encode(oversized, maxFrameBytes: 64)
        }
    }

    @Test func unknownFieldsSurviveDecoding() throws {
        // A newer peer may send fields this build does not know (§11.4).
        var frame = request(9)
        try frame.request.merge(serializedBytes: [0xF8, 0x07, 0x01] as [UInt8]) // field 127, varint 1
        var decoder = FrameDecoder()
        decoder.append(try FrameCodec.encode(frame))
        let decoded = try #require(try decoder.next())
        #expect(decoded.request.id == 9)
        #expect(!decoded.request.unknownFields.data.isEmpty)
    }
}

@Suite struct OperationTests {
    @Test func scopesAreOrdered() {
        #expect(VPScope.full.permits(.approve))
        #expect(VPScope.approve.permits(.readOnly))
        #expect(!VPScope.readOnly.permits(.approve))
        #expect(!VPScope.unspecified.permits(.readOnly))
        #expect(!VPScope.UNRECOGNIZED(99).permits(.readOnly))
    }

    @Test func everyMutatingCallRequiresAtLeastApproveScope() {
        for op in VPOperation.allCases where op.requiresCommandID {
            #expect(op.requiredScope >= .approve, "\(op.rawValue)")
            #expect(op.shape == .call, "\(op.rawValue)")
        }
    }

    @Test func approveScopeCanOnlyRespondToRequests() {
        let approveOnly = VPOperation.allCases.filter { $0.requiredScope == .approve }
        #expect(approveOnly == [.requestRespond])
    }

    @Test func surfacePrewarmIsAFullScopeActionWhileListStaysReadOnly() {
        #expect(VPOperation.surfaceList.requiredScope == .readOnly)
        #expect(VPOperation.surfacePrewarm.requiredScope == .full)
        #expect(VPOperation.surfacePrewarm.shape == .call)
    }

    @Test func opNamesAreUnique() {
        let names = VPOperation.allCases.map(\.rawValue)
        #expect(Set(names).count == names.count)
    }
}
