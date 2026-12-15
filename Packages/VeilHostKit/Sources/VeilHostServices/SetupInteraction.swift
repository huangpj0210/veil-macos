import Foundation
import VeilProtocol
import VeilToolchain

/// Evaluate the current prompt or a recognized trailing menu after the PTY settles.
/// SGR is cosmetic. Cursor movement and other control sequences are ambiguous.
struct SetupInteractionEngine {
    private var tail = Data()
    private var truncated = false
    private var answered = Set<String>()
    var manual = false
    private let piInstaller: Bool
    private let nativeInstaller: String?
    private var menuTail = Data()

    init(flow: VPSetupFlow = .init()) {
        let policy = ProviderManifest.promptPolicy(driver: flow.driver, command: flow.command)
        if case .nativeUpgrade(let command) = policy, flow.action == .update, flow.stepAction == .update {
            nativeInstaller = command
        } else {
            nativeInstaller = nil
        }
        if case .singleKeyInstall = policy, flow.action == .install, flow.stepAction == .install {
            piInstaller = true
        } else {
            piInstaller = false
        }
    }

    // The official Pi menu ends in a newline and consumes exactly one raw key.
    // Only the fresh-install menu has these exact choices, in this order.
    private var piMenu: String? {
        guard piInstaller, menuTail.last == 10 else { return nil }
        let output = String(decoding: menuTail, as: UTF8.self)
            .replacingOccurrences(of: #"\x1B\[[0-9;]*m"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r\n", with: "\n")
        guard let header = output.range(of: "Choose an action:\n", options: .backwards),
              header.lowerBound == output.startIndex || output[output.index(before: header.lowerBound)] == "\n" else { return nil }
        let choices = output[header.upperBound...].split(separator: "\n").map {
            $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
        }
        guard choices.last == "n Do nothing" || choices.last == "n Do nothing (default)" else { return nil }
        return choices.joined(separator: "\n")
    }

    /// Kimi still presents a menu with --yes. Match the *selected* option,
    /// the complete choice set and the official native install command together.
    private var kimiMenu: (text: String, approve: Bool)? {
        guard let install = nativeInstaller, menuTail.range(of: Data("Continue with current version".utf8)) != nil else { return nil }
        let output = String(decoding: menuTail, as: UTF8.self)
            .replacingOccurrences(of: #"\x1B\[(?:[0-9;]*m|\?25[hl])"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r\n", with: "\n")
        let lines = output.split(separator: "\n").map {
            $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
        }.filter { !$0.isEmpty }
        guard let hint = lines.lastIndex(of: "↑↓ choose · Enter confirm · Esc continue"),
              lines.count == hint + 3, lines[hint + 1].contains("Install update now ("),
              lines[hint + 2].contains("Continue with current version") else { return nil }
        let text = lines.suffix(7).joined(separator: "\n")
        guard hint >= 4,
              lines[hint - 4].wholeMatch(of: /Current:?\s+[0-9]+\.[0-9]+\.[0-9]+/) != nil,
              let target = lines[hint - 3].wholeMatch(of: /Target:?\s+([0-9]+\.[0-9]+\.[0-9]+)/),
              lines[hint - 2].wholeMatch(of: /Source:?\s+native/) != nil,
              [install, "Command " + install, "Command: " + install].contains(lines[hint - 1]),
              let selected = lines[hint + 1].wholeMatch(of: /[>❯]\s+Install update now \(([0-9]+\.[0-9]+\.[0-9]+)\)/),
              selected.1 == target.1, lines[hint + 2] == "Continue with current version"
        else { return (text, false) }
        return (text, true)
    }

    mutating func feed(_ bytes: Data) {
        if piInstaller || nativeInstaller != nil {
            menuTail.append(bytes.suffix(4096))
            if menuTail.count > 4096 { menuTail.removeFirst(menuTail.count - 4096) }
        }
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

    // Private CSI parameters such as ?25l (hide cursor) are not questions.
    // Never use a cursor-edited or otherwise ambiguous row for automatic replies.
    var visibleLine: String? {
        if let kimiMenu { return kimiMenu.text }
        if let piMenu { return piMenu }
        guard !truncated, let raw = String(data: tail, encoding: .utf8) else { return nil }
        let row = raw.components(separatedBy: "\r").last ?? ""
        let text = row.replacingOccurrences(of: #"\x1B\[[0-?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return text
    }

    mutating func decide(update: Bool) -> Decision {
        guard let visibleLine else { return .show(.none) }
        if let kimiMenu {
            guard update, !manual, kimiMenu.approve, answered.insert("update").inserted else { return .show(.terminal) }
            return .reply("\r")
        }
        if let piMenu {
            guard !manual, piMenu == "y Install Pi (default)\nn Do nothing",
                  answered.insert("pi-install").inserted else { return .show(.terminal) }
            return .reply("y")
        }
        let line = visibleLine.lowercased()
        let plain = String(decoding: tail, as: UTF8.self)
            .replacingOccurrences(of: #"\x1B\[(?:[0-9;]*m|\?25[hl])"#, with: "", options: .regularExpression)
        let edited = plain.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        if ["downloading:", "installing:", "update available:", "checking for updates:"].contains(line) {
            return .show(.none)
        }
        let confirmation = ["[y/n]", "(y/n)", "[yes/no]"].contains(where: line.hasSuffix)
        if edited {
            return Self.prompt(line, confirmation: confirmation) == .show(.none) ? .show(.none) : .show(.terminal)
        }
        // This second prompt uses line input. Enter alone would launch Pi
        // inside the setup PTY and keep the installer open indefinitely.
        if piInstaller, !manual, visibleLine == "Start pi now? [Y/n]",
           answered.insert("pi-skip-launch").inserted {
            return .reply("n\r")
        }
        if update && !manual {
            let key: String
            let response: String
            let normalized = line.replacingOccurrences(of: #"[ ]+(?:\(y/n\)|\[yes/no\])$"#, with: " [y/n]", options: .regularExpression)
            switch normalized {
            case "proceed with update? [y/n]", "continue with update? [y/n]", "install update? [y/n]",
                 "update now? [y/n]", "continue with the update? [y/n]", "do you want to update? [y/n]":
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
