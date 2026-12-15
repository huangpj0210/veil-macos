import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

/// A separate capability, never inferred from support for a normal turn.
public protocol ToolFreeGeneration: ProviderDriver {
    func generateText(_ input: String, request: SessionRequest) async throws -> String
}

extension ClaudeDriver: ToolFreeGeneration {
    static func utilityArguments(_ selection: ModelSelection) -> [String] {
        var args = ["-p", "--tools", "", "--strict-mcp-config", "--disable-slash-commands",
                    "--no-session-persistence", "--output-format", "text", "--max-turns", "1",
                    "--settings", #"{"disableAllHooks":true}"#]
        if let model = selection.model { args += ["--model", model] }
        if let effort = selection.options["effort"], !effort.isEmpty { args += ["--effort", effort] }
        return args
    }

    public func generateText(_ input: String, request: SessionRequest) async throws -> String {
        guard let path = locateExecutable(override: request.executablePath, environment: request.environment),
              request.mcp == nil, request.externalMCP.isEmpty, input.utf8.count <= 8192 else {
            throw ProviderFailure(VPErrorCode.providerUnsupported)
        }
        // Pass text on stdin, never in the OS-visible argv or a prompt file.
        let output = try await CommandRunner.run(path, Self.utilityArguments(request.selection), environment: request.environment,
            directory: request.workspacePath, timeout: .seconds(30), maxOutputBytes: 8192, standardInput: Data(input.utf8),
            onStart: { request.processObserver?.started($0, kind: kind, owner: request.sessionID.rawValue) },
            onExit: { request.processObserver?.exited($0) })
        guard output.succeeded else { throw ProviderFailure(VPErrorCode.providerProcessExited) }
        return output.trimmedStdout
    }
}
