import Foundation
import os
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

/// Resuming a native session the agent no longer has. The error text in each
/// case is what the installed CLI answered when asked for a made-up id.
@Suite("Lost native sessions")
struct LostSessionMappingTests {
    private let instance = InstanceID("pin_x")

    private func request(resume: String?) -> SessionRequest {
        SessionRequest(threadID: ThreadID("thr_x"), sessionID: SessionID("ses_x"), instanceID: instance, workspacePath: "/work",
                       selection: ModelSelection(instance: instance), runtimeMode: .supervised,
                       resumeNativeSessionID: resume, environment: [:])
    }

    /// Answers every request with a fixed error, except `initialize`.
    private final class RejectingPeer: Sendable {
        let toClient: AsyncStream<Data>
        private let output: AsyncStream<Data>.Continuation
        private let initialize: String
        private let error: String
        let methods = OSAllocatedUnfairLock(initialState: [String]())

        init(initialize: String, error: String) {
            (toClient, output) = AsyncStream<Data>.makeStream()
            self.initialize = initialize
            self.error = error
        }

        func receive(_ data: Data) -> Bool {
            guard let message = try? JSONValue.parse(Data(data.dropLast())),
                  let method = message["method"]?.string, let id = message["id"]?.int else { return true }
            methods.withLock { $0.append(method) }
            let body = method == "initialize" ? #""result":\#(initialize)"# : #""error":\#(error)"#
            output.yield(Data((#"{"jsonrpc":"2.0","id":\#(id),\#(body)}"# + "\n").utf8))
            return true
        }

        func finish() { output.finish() }
    }

    /// codex 0.175.0, `thread/resume` with an unknown id.
    @Test func codexReportsAMissingRolloutAsSessionLost() async throws {
        let peer = RejectingPeer(initialize: #"{"userAgent":"fake"}"#,
                                 error: #"{"code":-32600,"message":"no rollout found for thread id 0199a3f2-7b1c-7d2e-9f00-aabbccddeeff"}"#)
        let server = CodexAppServer(rpc: JSONRPCConnection(input: peer.toClient, writer: { peer.receive($0) }), process: nil,
                                    instanceID: instance, observer: nil)
        try await server.initialize()
        do {
            _ = try await server.openThread(request(resume: "0199a3f2-7b1c-7d2e-9f00-aabbccddeeff"))
            Issue.record("the resume must fail")
        } catch let failure as ProviderFailure {
            #expect(failure.error.code == VPErrorCode.providerSessionLost)
            #expect(failure.error.args["driver"] == "codex")
        }
        #expect(peer.methods.withLock { $0 }.contains("thread/resume"))
        peer.finish()
    }

    /// The same answer to `thread/start` is not about a stored session.
    @Test func codexStartFailuresStayProtocolErrors() async throws {
        let peer = RejectingPeer(initialize: #"{"userAgent":"fake"}"#,
                                 error: #"{"code":-32600,"message":"no rollout found for thread id 0199"}"#)
        let server = CodexAppServer(rpc: JSONRPCConnection(input: peer.toClient, writer: { peer.receive($0) }), process: nil,
                                    instanceID: instance, observer: nil)
        try await server.initialize()
        do {
            _ = try await server.openThread(request(resume: nil))
            Issue.record("the start must fail")
        } catch let failure as ProviderFailure {
            #expect(failure.error.code == VPErrorCode.providerProtocolError)
        }
        peer.finish()
    }

    @Test func acpResumeOfAMissingSessionIsSessionLostNotALoginProblem() async throws {
        // -32000 is also the code agents use for "sign in first"; the wording decides.
        let peer = RejectingPeer(initialize: #"{"protocolVersion":1,"agentCapabilities":{"loadSession":true}}"#,
                                 error: #"{"code":-32000,"message":"Session not found: s-gone"}"#)
        let rpc = JSONRPCConnection(input: peer.toClient, writer: { peer.receive($0) }, includeVersion: true)
        do {
            _ = try await ACPSession.open(rpc: rpc, process: nil, profile: .kimi, request: request(resume: "s-gone"))
            Issue.record("the resume must fail")
        } catch let failure as ProviderFailure {
            #expect(failure.error.code == VPErrorCode.providerSessionLost)
            #expect(failure.error.recovery.isEmpty)
        }
        peer.finish()
    }

    @Test func acpSetupFailuresKeepTheirMeaning() {
        func code(_ message: String, data: JSONValue? = nil, rpcCode: Int64 = -32000, resume: Bool) -> String {
            ACPMapping.setupFailure(.init(code: rpcCode, message: message, data: data), driver: "grok", instance: instance,
                                    attemptedResume: resume).code
        }
        // A missing session only when a resume was attempted.
        #expect(code("Session not found locally", resume: true) == VPErrorCode.providerSessionLost)
        #expect(code("Internal error", data: ["details": "ACP session not found: abc"], rpcCode: -32603, resume: true)
            == VPErrorCode.providerSessionLost)
        #expect(code("Session not found locally", resume: false) == VPErrorCode.providerNotLoggedIn)
        // Sign-in and quota problems are not a lost session, resume or not.
        #expect(code("Authentication required", resume: true) == VPErrorCode.providerNotLoggedIn)
        #expect(code("Session expired. Run `grok login` to re-authenticate.", resume: true) == VPErrorCode.providerNotLoggedIn)
        #expect(code("Quota exhausted.", resume: true) == VPErrorCode.providerRateLimited)
        #expect(code("Something else broke", rpcCode: -32603, resume: true) == VPErrorCode.providerTurnFailed)
    }

    /// claude 2.1.346: `--resume <unknown>` exits before `initialize` is
    /// answered and says why on stderr.
    @Test func claudeMissingConversationIsSessionLost() {
        let tail = StderrTailBuffer()
        tail.append(Data("No conversation found with session ID: 0199a3f2-7b1c-7d2e-9f00-aabbccddeeff\n".utf8))
        let handshake = ProviderFailure(VPErrorCode.providerProtocolError, ["driver": "claude", "step": "initialize"])

        let lost = ClaudeDriver.initializeFailure(handshake, stderrTail: tail, attemptedResume: true) as? ProviderFailure
        #expect(lost?.error.code == VPErrorCode.providerSessionLost)
        #expect(lost?.error.args["driver"] == "claude")

        // A fresh session that dies the same way keeps the handshake error, now with the reason.
        let fresh = ClaudeDriver.initializeFailure(handshake, stderrTail: tail, attemptedResume: false) as? ProviderFailure
        #expect(fresh?.error.code == VPErrorCode.providerProtocolError)
        #expect(fresh?.error.args["detail"]?.hasPrefix("No conversation found") == true)

        // Some other reason on stderr is not a lost session.
        let other = StderrTailBuffer()
        other.append(Data("Error: invalid settings file\n".utf8))
        let failed = ClaudeDriver.initializeFailure(handshake, stderrTail: other, attemptedResume: true) as? ProviderFailure
        #expect(failed?.error.code == VPErrorCode.providerProtocolError)
        #expect(failed?.error.args["detail"] == "Error: invalid settings file")
    }

    @Test func zcodeResumeOfAMissingSessionIsSessionLost() {
        let missing = JSONRPCConnection.RemoteError(code: -32603, message: "Session not found: sess_gone")
        #expect(ZCodeMapping.configurationFailure(missing, step: "session/resume").error.code == VPErrorCode.providerSessionLost)
        #expect(ZCodeMapping.configurationFailure(missing, step: "session/create").error.code == VPErrorCode.providerProtocolError)
        let model = JSONRPCConnection.RemoteError(code: -32603, message: "Provider Registry 中不存在 Model: x")
        #expect(ZCodeMapping.configurationFailure(model, step: "session/resume").error.code == VPErrorCode.providerModelUnavailable)
    }
}
