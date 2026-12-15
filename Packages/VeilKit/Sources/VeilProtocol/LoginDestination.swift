import Foundation

/// Browser actions are user-initiated. Reject credentials and OAuth return
/// destinations even if a vendor prints one as a clickable URL.
public enum LoginDestination {
    public enum Interaction: Sendable {
        case browser, pasteCode, optionalPaste, synchronizedMenu, deviceFragment
    }

    private static let interactions: [String: Interaction] = [
        "antigravity": .pasteCode, "claude": .optionalPaste,
        "devin": .synchronizedMenu, "kiro": .deviceFragment
    ]

    public static func interaction(for driver: String) -> Interaction {
        interactions[driver] ?? .browser
    }

    private static let domains: [String: [String]] = [
        "antigravity": ["accounts.google.com", "antigravity.google"],
        "claude": ["claude.ai", "anthropic.com", "claude.com"],
        "codex": ["auth.openai.com", "chatgpt.com"],
        "devin": ["devin.ai", "cognition.ai", "devinenterprise.com", "windsurf.com"],
        "grok": ["x.ai", "grok.com"],
        "kimi": ["kimi.com", "kimi.ai", "moonshot.cn"],
        "kiro": ["kiro.dev", "awsapps.com", "amazonaws.com", "signin.aws", "aws.amazon.com"],
        "zcode": ["bigmodel.cn", "z.ai", "zhipuai.cn"],
        "pi": ["auth.openai.com", "chatgpt.com", "claude.ai", "anthropic.com", "github.com",
               "kimi.com", "kimi.ai", "x.ai", "openrouter.ai", "meta.com"],
        "opencode": ["auth.openai.com", "chatgpt.com", "github.com", "x.ai", "poe.com", "gitlab.com"]
    ]

    public static func url(_ value: String, driver: String) -> URL? {
        guard value.utf8.count <= 8192,
              let url = URL(string: value, encodingInvalidCharacters: false),
              url.scheme == "https", url.user == nil, url.password == nil, url.port == nil,
              let host = url.host()?.lowercased(),
              domains[driver]?.contains(where: { host == $0 || host.hasSuffix("." + $0) }) == true,
              !url.path.lowercased().contains("callback"),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              !(components.queryItems ?? []).contains(where: {
                  let name = $0.name.lowercased()
                  return name.hasSuffix("token") || ["code", "api_key", "authorization", "password", "secret"].contains(name)
              }) else { return nil }
        if let fragment = url.fragment, fragment.contains("=") {
            guard interaction(for: driver) == .deviceFragment, fragment.hasPrefix("/device?user_code="),
                  !fragment.contains("&") else { return nil }
        }
        return url
    }
}
