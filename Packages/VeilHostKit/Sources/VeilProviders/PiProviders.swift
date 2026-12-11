import Foundation
import VeilEngine

/// Upstream model providers supported by Pi 1.7.0 in a single isolated
/// instance (`pi auth login` / env API keys / `pi auth logout`).
/// Multi-field cloud setups (Bedrock, Vertex, Azure, Cloudflare) stay out of
/// this list and use the advanced terminal configure action (`pi`).
public enum PiProviders {
    public static let logoutArguments = ["auth", "logout"]

    public static let oauthNames: [String: String] = [
        "openai-codex": "OpenAI (ChatGPT Plus/Pro)",
        "openai": "OpenAI (ChatGPT subscription)",
        "anthropic": "Anthropic (Claude Pro/Max)",
        "github-copilot": "GitHub Copilot",
        "kimi-coding": "Kimi Code (subscription)",
        "xai": "xAI (Grok/X subscription)",
        "openrouter": "OpenRouter",
        "meta": "Meta (Muse subscription)",
    ]

    public static let options: [ModelProviderOption] = [
        // Subscription / OAuth providers (some also accept API keys)
        ModelProviderOption(id: "openai-codex", displayName: "OpenAI (ChatGPT Plus/Pro)", accountLogin: true, apiKeyEnvVar: nil),
        ModelProviderOption(id: "openai", displayName: "OpenAI", accountLogin: true, apiKeyEnvVar: "OPENAI_API_KEY"),
        ModelProviderOption(id: "anthropic", displayName: "Anthropic", accountLogin: true, apiKeyEnvVar: "ANTHROPIC_API_KEY"),
        ModelProviderOption(id: "github-copilot", displayName: "GitHub Copilot", accountLogin: true, apiKeyEnvVar: "COPILOT_GITHUB_TOKEN"),
        ModelProviderOption(id: "kimi-coding", displayName: "Kimi For Coding", accountLogin: true, apiKeyEnvVar: "KIMI_API_KEY"),
        ModelProviderOption(id: "xai", displayName: "xAI", accountLogin: true, apiKeyEnvVar: "XAI_API_KEY"),
        ModelProviderOption(id: "openrouter", displayName: "OpenRouter", accountLogin: true, apiKeyEnvVar: "OPENROUTER_API_KEY"),
        ModelProviderOption(id: "meta", displayName: "Meta", accountLogin: true, apiKeyEnvVar: "META_API_KEY"),

        // API-key-only providers
        ModelProviderOption(id: "google", displayName: "Google Gemini", accountLogin: false, apiKeyEnvVar: "GEMINI_API_KEY"),
        ModelProviderOption(id: "deepseek", displayName: "DeepSeek", accountLogin: false, apiKeyEnvVar: "DEEPSEEK_API_KEY"),
        ModelProviderOption(id: "mistral", displayName: "Mistral", accountLogin: false, apiKeyEnvVar: "MISTRAL_API_KEY"),
        ModelProviderOption(id: "groq", displayName: "Groq", accountLogin: false, apiKeyEnvVar: "GROQ_API_KEY"),
        ModelProviderOption(id: "cerebras", displayName: "Cerebras", accountLogin: false, apiKeyEnvVar: "CEREBRAS_API_KEY"),
        ModelProviderOption(id: "zai", displayName: "Z.AI Coding Plan", accountLogin: false, apiKeyEnvVar: "ZAI_API_KEY"),
        ModelProviderOption(id: "zai-coding-cn", displayName: "Z.AI Coding Plan (China)", accountLogin: false, apiKeyEnvVar: "ZAI_CODING_CN_API_KEY"),
        ModelProviderOption(id: "minimax", displayName: "MiniMax", accountLogin: false, apiKeyEnvVar: "MINIMAX_API_KEY"),
        ModelProviderOption(id: "minimax-cn", displayName: "MiniMax (China)", accountLogin: false, apiKeyEnvVar: "MINIMAX_CN_API_KEY"),
        ModelProviderOption(id: "moonshotai", displayName: "Moonshot AI", accountLogin: false, apiKeyEnvVar: "MOONSHOT_API_KEY"),
        ModelProviderOption(id: "moonshotai-cn", displayName: "Moonshot AI (China)", accountLogin: false, apiKeyEnvVar: "MOONSHOT_API_KEY"),
        ModelProviderOption(id: "opencode", displayName: "OpenCode Zen", accountLogin: false, apiKeyEnvVar: "OPENCODE_API_KEY"),
        ModelProviderOption(id: "opencode-go", displayName: "OpenCode Go", accountLogin: false, apiKeyEnvVar: "OPENCODE_API_KEY"),
        ModelProviderOption(id: "vercel-ai-gateway", displayName: "Vercel AI Gateway", accountLogin: false, apiKeyEnvVar: "AI_GATEWAY_API_KEY"),
        ModelProviderOption(id: "huggingface", displayName: "Hugging Face", accountLogin: false, apiKeyEnvVar: "HF_TOKEN"),
        ModelProviderOption(id: "fireworks", displayName: "Fireworks", accountLogin: false, apiKeyEnvVar: "FIREWORKS_API_KEY"),
        ModelProviderOption(id: "together", displayName: "Together AI", accountLogin: false, apiKeyEnvVar: "TOGETHER_API_KEY"),
        ModelProviderOption(id: "baseten", displayName: "Baseten", accountLogin: false, apiKeyEnvVar: "BASETEN_API_KEY"),
        ModelProviderOption(id: "nvidia", displayName: "NVIDIA NIM", accountLogin: false, apiKeyEnvVar: "NVIDIA_API_KEY"),
        ModelProviderOption(id: "ant-ling", displayName: "Ant Ling", accountLogin: false, apiKeyEnvVar: "ANT_LING_API_KEY"),
        ModelProviderOption(id: "xiaomi", displayName: "Xiaomi MiMo", accountLogin: false, apiKeyEnvVar: "XIAOMI_API_KEY"),
        ModelProviderOption(id: "xiaomi-token-plan-cn", displayName: "Xiaomi Token Plan CN", accountLogin: false, apiKeyEnvVar: "XIAOMI_TOKEN_PLAN_CN_API_KEY"),
        ModelProviderOption(id: "xiaomi-token-plan-ams", displayName: "Xiaomi Token Plan AMS", accountLogin: false, apiKeyEnvVar: "XIAOMI_TOKEN_PLAN_AMS_API_KEY"),
        ModelProviderOption(id: "xiaomi-token-plan-sgp", displayName: "Xiaomi Token Plan SGP", accountLogin: false, apiKeyEnvVar: "XIAOMI_TOKEN_PLAN_SGP_API_KEY"),
        ModelProviderOption(id: "qwen-token-plan", displayName: "Qwen Token Plan Team", accountLogin: false, apiKeyEnvVar: "QWEN_TOKEN_PLAN_TEAM_API_KEY"),
        ModelProviderOption(id: "qwen-token-plan-cn", displayName: "Qwen Token Plan Team CN", accountLogin: false, apiKeyEnvVar: "QWEN_TOKEN_PLAN_TEAM_CN_API_KEY"),
        ModelProviderOption(id: "qwen-token-plan-individual", displayName: "Qwen Token Plan Individual", accountLogin: false, apiKeyEnvVar: "QWEN_TOKEN_PLAN_INDIVIDUAL_API_KEY"),
        ModelProviderOption(id: "qwen-token-plan-individual-cn", displayName: "Qwen Token Plan Individual CN", accountLogin: false, apiKeyEnvVar: "QWEN_TOKEN_PLAN_INDIVIDUAL_CN_API_KEY"),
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
