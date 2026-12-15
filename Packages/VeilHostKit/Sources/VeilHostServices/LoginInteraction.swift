import Foundation
import VeilProtocol

/// Short-lived decoder for a single official login process. No PTY text, even
/// partial reads or terminal echo, belongs in setup output or the transcript.
struct LoginInteraction {
    private var buffer = Data()
    private(set) var challenge = VPLoginChallenge()
    private var submittedSecret = false
    private var devin = DevinLoginMenu()

    mutating func answered(_ data: Data) {
        buffer.removeAll()
        if data == Data("\u{1b}[A".utf8) || data == Data("\u{1b}[B".utf8) {
            devin.moved()
            challenge.selection = ""
            return
        }
        devin = DevinLoginMenu()
        submittedSecret = data.count > 1 && challenge.kind != .confirm && challenge.selection != "domain"
        challenge = .with { $0.kind = .submitted }
    }

    mutating func feed(_ bytes: Data, driver: String, acceptsInput: Bool) {
        // The next chunk may contain both terminal echo and an application
        // redraw. Do not retain it or offer links from it after secret input.
        if submittedSecret { return }
        let synchronizedMenu = LoginDestination.interaction(for: driver) == .synchronizedMenu
        if synchronizedMenu, acceptsInput, devin.feed(bytes, challenge: &challenge) {
            buffer.removeAll()
            return
        }
        buffer.append(bytes.suffix(16384))
        if buffer.count > 16384 { buffer.removeFirst(buffer.count - 16384) }
        let text = String(decoding: buffer, as: UTF8.self)
            .replacingOccurrences(of: #"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\|$)"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\x1b\[[0-?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let tail = lines.suffix(6).joined(separator: "\n").lowercased()
        let last = lines.last?.lowercased() ?? ""
        if let url = Self.authorizationURL(in: text, driver: driver) { challenge.authorizationURL = url }
        if let code = Self.deviceCode(in: text) { challenge.deviceCode = code }
        if acceptsInput {
            if synchronizedMenu && (last.contains("what domain do you use devin on") || last.contains("e.g. acme") || last.contains("paste") && last.contains("token") && !last.contains("manually")) {
                challenge.kind = .secret
                challenge.selection = last.contains("token") ? "token" : "domain"
                return
            }
            if challenge.deviceCode.isEmpty, ["paste", "enter", "provide", "input"].contains(where: last.contains),
               ["code", "token", "callback", "redirect", "url", "key"].contains(where: last.contains),
               !last.contains("https://"), !last.contains("in your browser"), !last.contains("on the website"),
               !last.contains("device code"), !last.contains("enter the following") {
                challenge.kind = .secret
                return
            }
            if last.hasSuffix("[y/n]") || last.hasSuffix("(y/n)") {
                challenge.kind = .confirm
                return
            }
            let devinMenu = synchronizedMenu && tail.contains("browser") && !tail.contains("opening")
                && !tail.contains("waiting") && !tail.contains("opened")
            let menu = ["❯", "➜", "▶", "↑↓", "arrow keys", "select a", "choose a"].contains(where: tail.contains)
            if (devinMenu || menu) && challenge.authorizationURL.isEmpty && challenge.deviceCode.isEmpty {
                challenge.kind = .choice
                if synchronizedMenu { challenge.selection = ""; return }
                let active = lines.last { line in ["❯", "➜", "▶", ">"].contains { line.hasPrefix($0) } }
                challenge.selection = Self.option(active?.lowercased() ?? "")
                return
            }
            if last.contains("press enter") || last.contains("press return") {
                challenge.kind = .enter
                return
            }
        }
        if !challenge.authorizationURL.isEmpty || !challenge.deviceCode.isEmpty ||
            last.contains("browser") || last.contains("waiting for authorization") {
            challenge.kind = .browser
        }
    }

    // Fixed labels only. Never use a menu row as a channel for arbitrary output.
    private static func option(_ line: String) -> String {
        ["default browser", "browser", "api key", "device code", "aws builder id", "iam identity center",
         "google", "github", "cancel"].first(where: line.contains) ?? ""
    }

    private static func deviceCode(in text: String) -> String? {
        let pattern = #"(?i)(?:device code|user code|verification code|one.time code|enter (?:the )?(?:following )?code|^code|user_code=|userCode=)\s*[:：]?\s*([A-Z0-9]{4,6}-[A-Z0-9]{4,6}|[0-9]{6,10}|[A-Z0-9]{8})(?=\s|&|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .anchorsMatchLines),
              let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        let value = String(text[range])
        return value == value.uppercased() ? value : nil
    }

    private static func authorizationURL(in text: String, driver: String) -> String? {
        // A read may end mid-URL. Only publish a delimited HTTPS destination.
        let pattern = #"https://[^\s<>\x00-\x1f]+(?=\s)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: text) else { continue }
            let value = String(text[range])
            if LoginDestination.url(value, driver: driver) != nil { return value }
        }
        return nil
    }
}
