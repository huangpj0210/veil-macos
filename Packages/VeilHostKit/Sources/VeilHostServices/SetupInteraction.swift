import Foundation
import VeilProtocol

/// Evaluate only the current unterminated line after the PTY has settled.
/// SGR is cosmetic. Cursor movement and other control sequences are ambiguous.
struct SetupInteractionEngine {
    private var tail = Data()
    private var truncated = false
    private var answered = Set<String>()
    var manual = false

    mutating func feed(_ bytes: Data) {
        if let newline = bytes.lastIndex(of: 10) {
            tail = Data(bytes.suffix(from: bytes.index(after: newline)).suffix(2049))
            truncated = false
        } else if !truncated {
            tail.append(bytes.prefix(2049))
        }
        truncated = tail.count > 2048
    }

    enum Decision: Equatable {
        case show(VPSetupInteraction)
        case reply(String)
    }

    mutating func decide(update: Bool) -> Decision {
        guard !truncated, let raw = String(data: tail, encoding: .utf8) else { return .show(.none) }
        let line = raw.replacingOccurrences(of: #"\x1B\[[0-9;]*m"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces).lowercased()
        guard !line.isEmpty else { return .show(.none) }
        if line.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            return line.contains("?") || line.contains("❯") || line.contains("enter") || line.hasSuffix(":")
                ? .show(.terminal) : .show(.none)
        }
        let confirmation = ["[y/n]", "(y/n)", "[yes/no]"].contains(where: line.hasSuffix)
        if update && !manual {
            let key: String
            let response: String
            switch line {
            case "proceed with update? [y/n]", "continue with update? [y/n]", "install update? [y/n]",
                 "update now? [y/n]", "proceed with update? (y/n)", "do you want to update? [y/n]":
                key = "update"
                response = "y\r"
            case "press enter to update", "press enter to start update", "press enter to continue the update":
                key = "update"
                response = "\r"
            case "update complete. press enter to exit", "update complete. press any key to exit":
                key = "exit"
                response = "\r"
            default: return Self.prompt(line, confirmation: confirmation)
            }
            if answered.insert(key).inserted { return .reply(response) }
        }
        return Self.prompt(line, confirmation: confirmation)
    }

    private static func prompt(_ line: String, confirmation: Bool) -> Decision {
        if confirmation && !line.hasSuffix("[yes/no]") { return .show(.confirm) }
        if ["profile name:", "enter profile name:", "workspace name:",
            "organization:", "region:", "start url:", "enter start url:"].contains(line) { return .show(.line) }
        if confirmation || line.hasSuffix(":") || line.hasSuffix("?") || line.contains("press enter")
            || line.contains("press any key") || line.contains("use arrow keys") || line.contains("❯") {
            return .show(.terminal)
        }
        return .show(.none)
    }
}
