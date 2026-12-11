import Darwin
import Foundation
import os
import VeilEngine

struct GuardrailLoadResult: Sendable, Equatable {
    var policy: GuardrailPolicy?
    var invalid: Bool
}

enum GuardrailLoader {
    private static let log = Logger(subsystem: "com.veildawn.veil.veild", category: "guardrails")
    private static let maxFileBytes = 512 * 1024

    static func globalPath(dataDirectory: String) -> String {
        (dataDirectory as NSString).appendingPathComponent("guardrails.json")
    }

    static func projectPath(projectRoot: String) -> String {
        ((projectRoot as NSString).appendingPathComponent(".veil") as NSString).appendingPathComponent("guardrails.json")
    }

    static func load(fileAt path: String) -> GuardrailLoadResult {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT || errno == ENOTDIR {
                return GuardrailLoadResult(policy: nil, invalid: false)
            }
            log.warning("failed to open guardrails at \(path, privacy: .public): errno=\(errno)")
            return GuardrailLoadResult(policy: nil, invalid: true)
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size >= 0, st.st_size <= off_t(maxFileBytes) else {
            log.warning("invalid guardrail file metadata or size at \(path, privacy: .public)")
            return GuardrailLoadResult(policy: nil, invalid: true)
        }

        var data = Data()
        data.reserveCapacity(min(Int(st.st_size), maxFileBytes))
        var buf = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = buf.withUnsafeMutableBytes { ptr in
                Darwin.read(fd, ptr.baseAddress, ptr.count)
            }
            if count > 0 {
                if data.count + count > maxFileBytes {
                    log.warning("guardrail file exceeded \(maxFileBytes) bytes at \(path, privacy: .public)")
                    return GuardrailLoadResult(policy: nil, invalid: true)
                }
                data.append(buf, count: count)
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                log.warning("failed reading guardrails at \(path, privacy: .public): errno=\(errno)")
                return GuardrailLoadResult(policy: nil, invalid: true)
            }
        }

        do {
            let policy = try JSONDecoder().decode(GuardrailPolicy.self, from: data)
            let invalidIDs = CommandGuardrails.validate(policy)
            if !invalidIDs.isEmpty {
                log.warning("invalid guardrail rules in \(path, privacy: .public): \(invalidIDs.joined(separator: ","), privacy: .public)")
                return GuardrailLoadResult(policy: nil, invalid: true)
            }
            return GuardrailLoadResult(policy: policy, invalid: false)
        } catch {
            log.warning("failed to load guardrails at \(path, privacy: .public): \(String(describing: error), privacy: .public)")
            return GuardrailLoadResult(policy: nil, invalid: true)
        }
    }
}
