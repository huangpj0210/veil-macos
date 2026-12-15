import Foundation

/// Only complete, standalone authorization URLs from a live login step.
/// Leave fallback links from a CLI which launches a browser itself to the user.
public struct SetupAuthorization: Sendable {
    private var screen = TerminalScreen(maxLines: 32)
    private var suppressed = false

    public init() {}

    public mutating func suppress() { suppressed = true }

    public mutating func receive(driver: String, bytes: Data, snapshot: Bool) -> URL? {
        if snapshot { suppress() }
        guard !suppressed else { return nil }
        screen.feed(bytes)
        return Self.candidate(driver: driver, output: screen.text)
    }

    private static let routes: [String: [String: Set<String>]] = [
        "codex": ["auth.openai.com": ["/oauth/authorize", "/codex/device"]],
        "claude": ["claude.ai": ["/oauth/authorize"], "console.anthropic.com": ["/oauth/authorize"]],
        "antigravity": ["accounts.google.com": ["/o/oauth2/v2/auth", "/o/oauth2/auth"]],
        "kiro": ["view.awsapps.com": ["/start/"], "device.sso.us-east-1.amazonaws.com": ["/"]],
        "grok": ["accounts.x.ai": ["/oauth2/authorize", "/oauth/authorize"]],
        "kimi": ["www.kimi.com": ["/code/authorize", "/code/login"], "www.kimi.ai": ["/code/authorize", "/code/login"]],
        "zcode": ["bigmodel.cn": ["/oauth/authorize"], "z.ai": ["/oauth/authorize"]],
        "devin": ["app.devin.ai": ["/cli/auth", "/oauth/authorize"]]
    ]

    public static func candidate(driver: String, output: String) -> URL? {
        guard let hosts = routes[driver] else { return nil }
        let context = output.lowercased()
        let failed = ["failed to open", "could not open", "unable to open", "couldn't open"].contains(where: context.contains)
        if !failed && ["opening", "opened", "launching", "launched", "automatically", "if your browser",
                       "if the browser", "if it doesn't", "if it doesn’t"].contains(where: context.contains) { return nil }
        for line in output.components(separatedBy: "\n").dropLast().reversed() {
            let value = line.trimmingCharacters(in: .whitespaces)
            guard let range = value.range(of: "https://") else { continue }
            let prefix = value[..<range.lowerBound].lowercased()
            guard prefix.isEmpty || ["open: ", "visit: ", "open ", "visit ", "login url: "].contains(prefix),
                  let url = URL(string: String(value[range.lowerBound...]), encodingInvalidCharacters: false),
                  url.user == nil, url.password == nil, url.port == nil,
                  let host = url.host(), hosts[host]?.contains(url.path(percentEncoded: true)) == true else { continue }
            return url
        }
        return nil
    }
}
