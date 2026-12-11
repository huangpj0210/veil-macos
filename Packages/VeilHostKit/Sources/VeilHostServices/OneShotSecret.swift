import Darwin
import Foundation
import os
import Security
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSystem

public protocol SecretVault: Sendable {
    func listNames() throws -> [String]
    func get(_ name: String) throws -> String?
    func set(_ name: String, value: String) throws
    func delete(_ name: String) throws
}

public final class InMemorySecretVault: SecretVault, @unchecked Sendable {
    private let storage = OSAllocatedUnfairLock(initialState: [String: String]())

    public init(_ initial: [String: String] = [:]) {
        storage.withLock { $0 = initial }
    }

    public func listNames() throws -> [String] {
        storage.withLock { $0.keys.sorted() }
    }

    public func get(_ name: String) throws -> String? {
        storage.withLock { $0[name] }
    }

    public func set(_ name: String, value: String) throws {
        storage.withLock { $0[name] = value }
    }

    public func delete(_ name: String) throws {
        _ = storage.withLock { $0.removeValue(forKey: name) }
    }
}

public struct KeychainSecretVault: SecretVault {
    public let service: String

    public init(service: String = "com.veildawn.veil.oneshot-secrets") {
        self.service = service
    }

    public func listNames() throws -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else {
            throw DomainError(VPErrorCode.secretUnavailable)
        }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.sorted()
    }

    public func get(_ name: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: name,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw DomainError(VPErrorCode.secretUnavailable)
        }
        return String(decoding: data, as: UTF8.self)
    }

    public func set(_ name: String, value: String) throws {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: name,
        ]
        let update: [String: Any] = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw DomainError(VPErrorCode.secretUnavailable) }
            return
        }
        guard status == errSecSuccess else { throw DomainError(VPErrorCode.secretUnavailable) }
    }

    public func delete(_ name: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: name,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DomainError(VPErrorCode.secretUnavailable)
        }
    }
}

public struct OneShotSecretOutcome: Sendable, Equatable {
    public var ok: Bool
    public var denied: Bool
    public var exitCode: Int32?
    public var output: String

    public init(ok: Bool, denied: Bool = false, exitCode: Int32? = nil, output: String = "") {
        self.ok = ok
        self.denied = denied
        self.exitCode = exitCode
        self.output = output
    }
}

/// Executes a single command with a secret injected ONLY for that child process
/// after explicit high-risk user approval (with Face ID on iPhone), never
/// writing the secret to transcripts or returning it to the model.
actor OneShotSecretService {
    private let processor: CommandProcessor
    private let vault: any SecretVault
    private let runtimeSecretsDirectory: String

    init(processor: CommandProcessor, vault: any SecretVault, runtimeSecretsDirectory: String) {
        self.processor = processor
        self.vault = vault
        self.runtimeSecretsDirectory = runtimeSecretsDirectory
    }

    func listNames() throws -> [String] {
        try vault.listNames()
    }

    func set(_ name: String, value: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DomainError(VPErrorCode.invalidArgument, ["field": "name"]) }
        try vault.set(trimmed, value: value)
    }

    func delete(_ name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw DomainError(VPErrorCode.invalidArgument, ["field": "name"]) }
        try vault.delete(trimmed)
    }

    private static let blockedEnvVars: Set<String> = [
        "PATH", "HOME", "SHELL", "ZDOTDIR", "IFS", "ENV", "BASH_ENV", "CDPATH",
        "TMPDIR", "GIT_SSH_COMMAND", "GIT_ASKPASS", "SSH_ASKPASS", "SSH_AUTH_SOCK",
        "LD_PRELOAD", "LD_LIBRARY_PATH",
    ]

    static func validateEnvVar(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else { return nil }
        let upper = trimmed.uppercased()
        if blockedEnvVars.contains(upper) || upper.hasPrefix("DYLD_") || upper.hasPrefix("LD_") {
            return nil
        }
        return trimmed
    }

    static func purgeStaleFiles(in directory: String) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: directory) else { return }
        for entry in entries {
            let path = (directory as NSString).appendingPathComponent(entry)
            try? fm.removeItem(atPath: path)
        }
    }

    func execute(threadID: ThreadID, secretName: String, envVar: String, asFile: Bool, command: String,
                 cwd: String?, environment: [String: String], observer: (any ProcessObserver)?,
                 approvalTimeout: Duration = .seconds(300), commandTimeout: Duration = .seconds(120)) async throws -> OneShotSecretOutcome {
        guard (try vault.get(secretName)) != nil else {
            throw DomainError("secret.not_found", ["name": secretName])
        }
        guard let validEnvVar = Self.validateEnvVar(envVar) else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "env_var"])
        }
        guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DomainError(VPErrorCode.invalidArgument, ["field": "command"])
        }

        let sub = processor.bus.subscribe()
        defer { processor.bus.unsubscribe(sub.id) }

        let receipt = try await processor.submit(.openHostRequest(
            threadID: threadID,
            nativeID: "secret-\(UUID().uuidString)",
            kind: .permissionApproval,
            command: command,
            cwd: cwd,
            reason: "",
            paths: []
        ), origin: .agent(threadID))
        guard case let .request(requestID) = receipt.result else {
            throw DomainError(VPErrorCode.hostInternal)
        }

        let decision = await waitForDecision(requestID: requestID, stream: sub.stream, timeout: approvalTimeout)
        if decision == nil {
            _ = try? await processor.submit(
                .respondToRequest(requestID: requestID, decision: RequestDecision(kind: .cancel), signatureVerified: false),
                origin: .system
            )
        }
        guard decision == .accept || decision == .acceptForSession else {
            return OneShotSecretOutcome(ok: false, denied: true, exitCode: nil, output: "secret execution denied")
        }

        guard let secretValue = try vault.get(secretName) else {
            throw DomainError("secret.not_found", ["name": secretName])
        }

        var childEnv = environment
        childEnv["VEIL_SUBPROCESS"] = "1"
        var tempFilePath: String?
        if asFile {
            let dirURL = URL(fileURLWithPath: runtimeSecretsDirectory, isDirectory: true)
            try AgentEnvironment.directory(dirURL)
            let filePath = (runtimeSecretsDirectory as NSString).appendingPathComponent("sec-\(UUID().uuidString)")
            try Self.writePrivateSecretFile(Data(secretValue.utf8), atPath: filePath)
            tempFilePath = filePath
            childEnv[validEnvVar] = filePath
        } else {
            childEnv[validEnvVar] = secretValue
        }
        defer {
            if let tempFilePath { try? FileManager.default.removeItem(atPath: tempFilePath) }
        }

        let process = try ChildProcess(executable: "/bin/zsh", arguments: ["-c", command],
                                       environment: childEnv, directory: cwd, pipeStdin: false)
        observer?.started(process.stamp, kind: "secret.exec", owner: threadID.rawValue)
        defer { observer?.exited(process.stamp) }

        let (exitCode, rawOutput) = await Self.collect(process: process, timeout: commandTimeout)
        let redacted = Self.redact(rawOutput, secret: secretValue)
        return OneShotSecretOutcome(ok: exitCode == 0, denied: false, exitCode: exitCode, output: redacted)
    }

    private static func writePrivateSecretFile(_ data: Data, atPath path: String) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DomainError(VPErrorCode.secretUnavailable) }
        var closed = false
        defer { if !closed { close(fd) } }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, fchmod(fd, 0o600) == 0 else {
            try? FileManager.default.removeItem(atPath: path)
            throw DomainError(VPErrorCode.secretUnavailable)
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let wrote = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if wrote > 0 {
                    offset += wrote
                } else if wrote < 0 && errno == EINTR {
                    continue
                } else {
                    try? FileManager.default.removeItem(atPath: path)
                    throw DomainError(VPErrorCode.secretUnavailable)
                }
            }
        }
        close(fd)
        closed = true
    }

    private func waitForDecision(requestID: RequestID, stream: AsyncStream<CommitNotification>, timeout: Duration) async -> DecisionKind? {
        if let resolved = await currentDecision(requestID) { return resolved }
        return await withTaskGroup(of: DecisionKind?.self) { group in
            group.addTask {
                for await note in stream {
                    for event in note.events {
                        if case let .request(record) = event.payload, record.id == requestID, record.status != .open {
                            return record.resolution?.decision.kind
                        }
                    }
                }
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func currentDecision(_ requestID: RequestID) async -> DecisionKind? {
        await processor.read { state in
            guard let req = state.requests[requestID], req.status != .open else { return nil }
            return req.resolution?.decision.kind
        }
    }

    private static func redact(_ text: String, secret: String) -> String {
        guard !secret.isEmpty else { return text }
        return text.replacingOccurrences(of: secret, with: "[REDACTED]")
    }

    private static func collect(process: ChildProcess, timeout: Duration, limitBytes: Int = 65_536) async -> (Int32, String) {
        let outTask = Task {
            var buf = Data()
            for await chunk in process.stdout {
                if buf.count < limitBytes { buf.append(chunk.prefix(limitBytes - buf.count)) }
            }
            return buf
        }
        let errTask = Task {
            var buf = Data()
            for await chunk in process.stderr {
                if buf.count < limitBytes { buf.append(chunk.prefix(limitBytes - buf.count)) }
            }
            return buf
        }
        let fastCode = await process.wait(timeout: timeout)
        if fastCode == nil { await process.terminate() }
        let code: Int32
        if let fastCode { code = fastCode } else { code = await process.wait() }
        let drainDeadline = Task {
            try? await Task.sleep(for: .seconds(2))
            outTask.cancel()
            errTask.cancel()
        }
        let out = String(decoding: await outTask.value, as: UTF8.self)
        let err = String(decoding: await errTask.value, as: UTF8.self)
        drainDeadline.cancel()
        let combined = err.isEmpty ? out : (out.isEmpty ? err : out + "\n" + err)
        return (code, combined)
    }
}
