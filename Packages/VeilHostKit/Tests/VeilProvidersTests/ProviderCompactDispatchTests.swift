import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

private final class DefaultCompactSession: ProviderSession, @unchecked Sendable {
    let capabilities = Capabilities(permissionModes: [.autoAcceptEdits])
    let events: AsyncStream<SessionEvent> = AsyncStream { $0.finish() }

    func startTurn(_ turn: TurnStart) async throws {}
    func steer(_ input: TurnInput) async throws {}
    func interrupt() async throws {}
    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {}
    func close() async {}
}

private final class CustomCompactSession: ProviderSession, @unchecked Sendable {
    let capabilities = Capabilities(permissionModes: [.autoAcceptEdits])
    let events: AsyncStream<SessionEvent> = AsyncStream { $0.finish() }
    var compactCalls = 0
    var rollbackCalls = 0

    func startTurn(_ turn: TurnStart) async throws {}
    func steer(_ input: TurnInput) async throws {}
    func interrupt() async throws {}
    func respond(nativeRequestID: String, kind: RequestKind, decision: RequestDecision) async throws {}
    func compact() async throws { compactCalls += 1 }
    func rollback(turns: Int) async throws { rollbackCalls += turns }
    func close() async {}
}

@Suite struct ProviderCompactDispatchTests {
    @Test func compactDispatchesDynamicallyThroughProtocolExistential() async throws {
        let defaultSession: any ProviderSession = DefaultCompactSession()
        await #expect(throws: ProviderFailure(VPErrorCode.turnCompactionUnsupported)) {
            try await defaultSession.compact()
        }

        let customImpl = CustomCompactSession()
        let customSession: any ProviderSession = customImpl
        try await customSession.compact()
        #expect(customImpl.compactCalls == 1)
    }

    @Test func rollbackDispatchesDynamicallyThroughProtocolExistential() async throws {
        let defaultSession: any ProviderSession = DefaultCompactSession()
        await #expect(throws: ProviderFailure(VPErrorCode.turnRollbackUnsupported)) {
            try await defaultSession.rollback(turns: 1)
        }

        let customImpl = CustomCompactSession()
        let customSession: any ProviderSession = customImpl
        try await customSession.rollback(turns: 2)
        #expect(customImpl.rollbackCalls == 2)
    }
}
