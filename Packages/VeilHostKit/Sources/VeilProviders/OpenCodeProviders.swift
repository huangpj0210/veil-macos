import Foundation
import VeilEngine

/// Upstream model providers supported by OpenCode (`opencode auth login` / env API keys / `opencode auth logout`)
/// in a single isolated instance.
public enum OpenCodeProviders {
    public static let logoutArguments = ["auth", "logout"]

    public static let oauthNames: [String: String] = [
        "openai": "OpenAI (ChatGPT Plus/Pro)",
        "github-copilot": "GitHub Copilot",
        "xai": "xAI (SuperGrok)",
        "poe": "Poe",
        "gitlab": "GitLab",
    ]

    public static let options: [ModelProviderOption] = [
        // OAuth / subscription providers (some also accept API keys)
        ModelProviderOption(id: "openai", displayName: "OpenAI (ChatGPT Plus/Pro)", accountLogin: true, apiKeyEnvVar: "OPENAI_API_KEY"),
        ModelProviderOption(id: "github-copilot", displayName: "GitHub Copilot", accountLogin: true, apiKeyEnvVar: "GITHUB_TOKEN"),
        ModelProviderOption(id: "xai", displayName: "xAI", accountLogin: true, apiKeyEnvVar: "XAI_API_KEY"),
        ModelProviderOption(id: "poe", displayName: "Poe", accountLogin: true, apiKeyEnvVar: "POE_API_KEY"),
        ModelProviderOption(id: "gitlab", displayName: "GitLab", accountLogin: true, apiKeyEnvVar: nil),

        // API-key providers verified against `opencode 1.19.6` `/provider`
        ModelProviderOption(id: "opencode", displayName: "OpenCode Zen", accountLogin: false, apiKeyEnvVar: "OPENCODE_API_KEY"),
        ModelProviderOption(id: "opencode-go", displayName: "OpenCode Go", accountLogin: false, apiKeyEnvVar: "OPENCODE_API_KEY"),
        ModelProviderOption(id: "anthropic", displayName: "Anthropic", accountLogin: false, apiKeyEnvVar: "ANTHROPIC_API_KEY"),
        ModelProviderOption(id: "google", displayName: "Google Gemini", accountLogin: false, apiKeyEnvVar: "GEMINI_API_KEY"),
        ModelProviderOption(id: "openrouter", displayName: "OpenRouter", accountLogin: false, apiKeyEnvVar: "OPENROUTER_API_KEY"),
        ModelProviderOption(id: "deepseek", displayName: "DeepSeek", accountLogin: false, apiKeyEnvVar: "DEEPSEEK_API_KEY"),
        ModelProviderOption(id: "mistral", displayName: "Mistral", accountLogin: false, apiKeyEnvVar: "MISTRAL_API_KEY"),
        ModelProviderOption(id: "groq", displayName: "Groq", accountLogin: false, apiKeyEnvVar: "GROQ_API_KEY"),
        ModelProviderOption(id: "cerebras", displayName: "Cerebras", accountLogin: false, apiKeyEnvVar: "CEREBRAS_API_KEY"),
        ModelProviderOption(id: "zai", displayName: "Z.AI", accountLogin: false, apiKeyEnvVar: "ZHIPU_API_KEY"),
        ModelProviderOption(id: "zai-coding-plan", displayName: "Z.AI Coding Plan", accountLogin: false, apiKeyEnvVar: "ZHIPU_API_KEY"),
        ModelProviderOption(id: "minimax", displayName: "MiniMax", accountLogin: false, apiKeyEnvVar: "MINIMAX_API_KEY"),
        ModelProviderOption(id: "moonshotai", displayName: "Moonshot AI", accountLogin: false, apiKeyEnvVar: "MOONSHOT_API_KEY"),
        ModelProviderOption(id: "moonshotai-cn", displayName: "Moonshot AI (China)", accountLogin: false, apiKeyEnvVar: "MOONSHOT_API_KEY"),
        ModelProviderOption(id: "fireworks-ai", displayName: "Fireworks AI", accountLogin: false, apiKeyEnvVar: "FIREWORKS_API_KEY"),
        ModelProviderOption(id: "togetherai", displayName: "Together AI", accountLogin: false, apiKeyEnvVar: "TOGETHER_API_KEY"),
        ModelProviderOption(id: "vercel", displayName: "Vercel AI Gateway", accountLogin: false, apiKeyEnvVar: "AI_GATEWAY_API_KEY"),
        ModelProviderOption(id: "nvidia", displayName: "NVIDIA NIM", accountLogin: false, apiKeyEnvVar: "NVIDIA_API_KEY"),
        ModelProviderOption(id: "huggingface", displayName: "Hugging Face", accountLogin: false, apiKeyEnvVar: "HF_TOKEN"),
    ]

    public static var accountLoginTargets: [String: String] {
        var result: [String: String] = [:]
        for option in options where option.accountLogin {
            result[option.id] = oauthNames[option.id] ?? option.displayName
        }
        return result
    }

    public static var environmentVariables: [String: String] {
        var result: [String: String] = [:]
        for option in options {
            if let env = option.apiKeyEnvVar, !env.isEmpty {
                result[option.id] = env
            }
        }
        return result
    }
}
