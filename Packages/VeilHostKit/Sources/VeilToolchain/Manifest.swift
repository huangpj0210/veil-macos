import Foundation
import VeilSystem

/// What Veil knows about installing, updating and logging in to each agent
/// CLI (§7.8). Commands come only from this manifest and are always shown to
/// the user in full before anything runs (requirements §7.3 C8). The built-in
/// copy ships with the app; a signed online refresh comes later (PRV-12).
public struct ManifestEntry: Codable, Sendable, Equatable {
    public var driver: String
    public var executable: String
    public var defaultDirectories: [String]
    public var minimumVersion: String
    /// Newest version Veil knows is worth having (ONB-05, ONB-07): below it the
    /// agent is offered an update. Refreshed with the manifest, not by the app
    /// watching release feeds.
    public var recommendedVersion: String?
    public var knownBadVersions: [String]
    /// Official installer, exactly as the vendor documents it.
    public var installCommand: String
    public var installDomains: [String]
    /// The CLI's own updater, for installs Veil can prove are standalone.
    public var updateCommand: String
    /// Where the self-updater's downloads come from, shown before anything runs.
    public var updateDomains: [String]
    /// The full upgrade command for a Homebrew-owned install, when the vendor
    /// is published there; nil means Veil does not update those itself.
    public var homebrewUpdateCommand: String?
    /// The npm package, when the vendor is published on npm. An npm-owned
    /// install updates through the npm next to it: `npm install -g <package>@latest`.
    public var npmPackage: String?
    public var loginCommand: String?
    public var loginVariants: [String: String]?
    public var documentID: String
    /// Prints the version and nothing else happens (PRV-06), e.g. no background self-update.
    public var versionArguments: [String]
    /// Additional arguments passed when launching the CLI in `.configure` mode.
    public var configureArguments: [String]
    /// Whether the vendor's login command accepts interactive terminal input.
    public var loginAcceptsTerminalInput: Bool

    public init(driver: String, executable: String, defaultDirectories: [String], minimumVersion: String, recommendedVersion: String?,
                knownBadVersions: [String], installCommand: String, installDomains: [String], updateCommand: String,
                updateDomains: [String] = [], homebrewUpdateCommand: String? = nil, npmPackage: String? = nil, loginCommand: String?,
                documentID: String, versionArguments: [String] = ["--version"], loginVariants: [String: String]? = nil,
                configureArguments: [String] = [], loginAcceptsTerminalInput: Bool = true) {
        self.loginVariants = loginVariants
        self.driver = driver
        self.executable = executable
        self.defaultDirectories = defaultDirectories
        self.minimumVersion = minimumVersion
        self.recommendedVersion = recommendedVersion
        self.knownBadVersions = knownBadVersions
        self.installCommand = installCommand
        self.installDomains = installDomains
        self.updateCommand = updateCommand
        self.updateDomains = updateDomains
        self.homebrewUpdateCommand = homebrewUpdateCommand
        self.npmPackage = npmPackage
        self.loginCommand = loginCommand
        self.documentID = documentID
        self.versionArguments = versionArguments
        self.configureArguments = configureArguments
        self.loginAcceptsTerminalInput = loginAcceptsTerminalInput
    }
}

public enum ProviderManifest {
    /// Official commands as checked against each vendor's documentation on
    /// 2026-12-08; recommended versions and package-manager channels verified
    /// against the vendors' release endpoints on 2026-12-09.
    public static let builtIn: [ManifestEntry] = [
        ManifestEntry(driver: "claude", executable: "claude", defaultDirectories: ["~/.local/bin", "~/.claude/local", "/opt/homebrew/bin", "/usr/local/bin"],
                      minimumVersion: "2.1.0", recommendedVersion: "2.1.340", knownBadVersions: [],
                      installCommand: "curl -fsSL https://claude.ai/install.sh | bash",
                      installDomains: ["claude.ai", "downloads.claude.ai"], updateCommand: "claude update",
                      updateDomains: ["downloads.claude.ai"], homebrewUpdateCommand: "brew upgrade --cask claude-code",
                      npmPackage: "@anthropic-ai/claude-code", loginCommand: "claude auth login", documentID: "agents.claude"),
        ManifestEntry(driver: "codex", executable: "codex", defaultDirectories: ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "~/.npm-global/bin", "~/.bun/bin"],
                      minimumVersion: "0.147.0", recommendedVersion: "0.175.0", knownBadVersions: [],
                      installCommand: "curl -fsSL https://chatgpt.com/codex/install.sh | sh", installDomains: ["chatgpt.com", "github.com"],
                      updateCommand: "codex update", updateDomains: ["github.com"], homebrewUpdateCommand: "brew upgrade --cask codex",
                      npmPackage: "@openai/codex", loginCommand: "codex login", documentID: "agents.codex"),
        ManifestEntry(driver: "antigravity", executable: "agy", defaultDirectories: ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"],
                      minimumVersion: "1.5.0", recommendedVersion: nil,
                      knownBadVersions: [], installCommand: "curl -fsSL https://antigravity.google/cli/install.sh | bash",
                      installDomains: ["antigravity.google"], updateCommand: "agy update", updateDomains: ["antigravity.google"],
                      homebrewUpdateCommand: "brew upgrade --cask antigravity-cli", loginCommand: "agy acp --login", documentID: "agents.antigravity"),
        ManifestEntry(driver: "kiro", executable: "kiro-cli", defaultDirectories: ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"],
                      minimumVersion: "3.0.0", recommendedVersion: "3.10.0",
                      knownBadVersions: [], installCommand: "curl -fsSL https://cli.kiro.dev/install | bash", installDomains: ["cli.kiro.dev"],
                      updateCommand: "kiro-cli update", updateDomains: ["prod.download.cli.kiro.dev"],
                      homebrewUpdateCommand: "brew upgrade --cask kiro-cli", loginCommand: "kiro-cli login", documentID: "agents.kiro"),
        ManifestEntry(driver: "grok", executable: "grok", defaultDirectories: ["~/.grok/bin", "~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"],
                      minimumVersion: "1.0.0",
                      recommendedVersion: nil, knownBadVersions: [], installCommand: "curl -fsSL https://x.ai/cli/install.sh | bash",
                      installDomains: ["x.ai"], updateCommand: "grok update", updateDomains: ["x.ai"], homebrewUpdateCommand: "brew upgrade --cask grok-build", loginCommand: "grok --no-auto-update login",
                      documentID: "agents.grok", versionArguments: ["--no-auto-update", "--version"], configureArguments: ["--no-auto-update"]),
        /// ZCode ships its CLI inside the desktop app bundle; there is no bare
        /// `zcode` on PATH (the driver resolves ZCode.app itself). The Homebrew
        /// cask is the vendor's own distribution (`cdn-zcode.z.ai`); installs
        /// through it auto-update themselves, and Veil cannot prove ownership of
        /// an .app in /Applications, so updates stay manual either way.
        /// The login variants run only in the selected Veil instance.
        ManifestEntry(driver: "zcode", executable: "zcode", defaultDirectories: [], minimumVersion: "0.18.0",
                      recommendedVersion: nil, knownBadVersions: [],
                      installCommand: "brew install --cask zcode",
                      installDomains: ["cdn-zcode.z.ai", "github.com", "ghcr.io"],
                      updateCommand: "brew upgrade --cask zcode", updateDomains: ["cdn-zcode.z.ai", "github.com", "ghcr.io"],
                      homebrewUpdateCommand: "brew upgrade --cask zcode", loginCommand: "zcode login bigmodel", documentID: "agents.zcode",
                      loginVariants: ["bigmodel": "zcode login bigmodel", "zai": "zcode login zai"]),
        /// kimi-code is a Homebrew formula (not a cask). The install script and
        /// the self-updater download from the same domain, whose global mirror
        /// is code.kimi.ai; `kimi upgrade` picks the right command per install
        /// source itself (checked against the vendor's documentation 2026-12-09).
        ManifestEntry(driver: "kimi", executable: "kimi", defaultDirectories: ["~/.kimi-code/bin", "~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"],
                      minimumVersion: "2.9.0", recommendedVersion: "2.9.1", knownBadVersions: [],
                      installCommand: "curl -fsSL https://code.kimi.com/kimi-code/install.sh | bash",
                      installDomains: ["code.kimi.com", "code.kimi.ai"], updateCommand: "kimi upgrade --yes",
                      updateDomains: ["code.kimi.com", "code.kimi.ai"], homebrewUpdateCommand: "brew upgrade kimi-code",
                      npmPackage: "@moonshot-ai/kimi-code", loginCommand: "kimi login", documentID: "agents.kimi",
                      loginVariants: ["mainland-cn": "kimi login --region mainland-cn", "global": "kimi login --region global"],
                      loginAcceptsTerminalInput: false),
        ManifestEntry(driver: "pi", executable: "pi", defaultDirectories: ["~/.local/bin", "~/.pi/bin", "/opt/homebrew/bin", "/usr/local/bin"],
                      minimumVersion: "1.7.0", recommendedVersion: "1.7.0", knownBadVersions: [],
                      installCommand: "curl -fsSL https://pi.dev/install.sh | sh",
                      installDomains: ["pi.dev", "github.com", "registry.npmjs.org"], updateCommand: "pi update",
                      updateDomains: ["pi.dev", "github.com"], homebrewUpdateCommand: "brew upgrade pi-coding-agent", npmPackage: "@earendil-works/pi-coding-agent",
                      loginCommand: nil, documentID: "agents.pi",
                      loginVariants: [
                          "openai-codex": "pi auth login openai-codex",
                          "openai": "pi auth login openai",
                          "anthropic": "pi auth login anthropic",
                          "github-copilot": "pi auth login github-copilot",
                          "kimi-coding": "pi auth login kimi-coding",
                          "xai": "pi auth login xai",
                          "openrouter": "pi auth login openrouter",
                          "meta": "pi auth login meta",
                      ]),
        ManifestEntry(driver: "opencode", executable: "opencode",
                      defaultDirectories: ["~/.opencode/bin", "~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "~/.npm-global/bin", "~/.bun/bin"],
                      minimumVersion: "1.14.19", recommendedVersion: "1.19.6", knownBadVersions: [],
                      installCommand: "curl -fsSL https://opencode.ai/install | bash",
                      installDomains: ["opencode.ai", "github.com"], updateCommand: "opencode upgrade --method curl",
                      updateDomains: ["opencode.ai", "github.com"], homebrewUpdateCommand: "brew upgrade opencode",
                      npmPackage: "opencode-ai", loginCommand: nil, documentID: "agents.opencode",
                      loginVariants: [
                          "openai": "opencode auth login -p openai",
                          "github-copilot": "opencode auth login -p github-copilot",
                          "xai": "opencode auth login -p xai",
                          "poe": "opencode auth login -p poe",
                          "gitlab": "opencode auth login -p gitlab",
                      ]),
        ManifestEntry(driver: "devin", executable: "devin",
                      defaultDirectories: ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/Applications/Devin.app/Contents/Resources/app/extensions/windsurf/devin/bin"],
                      minimumVersion: "3000.16.16", recommendedVersion: "3000.17.16", knownBadVersions: [],
                      installCommand: "curl -fsSL https://cli.devin.ai/install.sh | bash",
                      installDomains: ["cli.devin.ai", "static.devin.ai"],
                      updateCommand: "devin update", updateDomains: ["static.devin.ai"],
                      homebrewUpdateCommand: "brew upgrade --cask devin-cli",
                      loginCommand: "devin --process-model in-process auth login",
                      documentID: "agents.devin",
                      configureArguments: ["--process-model", "in-process"]),
    ]

    /// Only built-in, exact commands can opt into menu-specific responses.
    public enum PromptPolicy: Sendable {
        case standard
        case singleKeyInstall
        case nativeUpgrade(installCommand: String)
    }

    public static func promptPolicy(driver: String, command: String) -> PromptPolicy {
        guard let entry = entry(for: driver) else { return .standard }
        switch driver {
        case "pi" where command == entry.installCommand: return .singleKeyInstall
        case "kimi" where command == entry.updateCommand: return .nativeUpgrade(installCommand: entry.installCommand)
        default: return .standard
        }
    }

    public static func entry(for driver: String) -> ManifestEntry? { builtIn.first { $0.driver == driver } }
}

/// How an installed CLI is owned, which decides how (and whether) Veil may
/// update it (§7.8). Only an owner that provably manages the install updates it.
public enum InstallOwnership: Equatable, Sendable {
    case standalone
    case homebrew(prefix: String)
    case packageManager(root: String)
    /// A version manager (mise, asdf, …) pins the exact version; updating
    /// behind its back would fight it, so Veil only points at the manual way.
    case versionManager
    case unknown

    /// Path fragments of version managers that pin exact tool versions.
    private static let versionManagerMarkers = [
        "/mise/installs/", "/.asdf/installs/", "/.volta/", "/.rtx/installs/", "/.proto/tools/",
        "/.nvm/", "/.fnm/", "/.nodenv/", "/.pyenv/", "/.rbenv/", "/.nix-profile/", "/nix/store/", "/.cargo/", "/.local/share/uv/",
    ]

    public static func detect(executable: String, fileManager: FileManager = .default) -> InstallOwnership {
        // The whole symlink chain, so shims and bin links land where the bytes
        // actually are; only the target's location proves ownership.
        let path = (executable as NSString).resolvingSymlinksInPath
        // Version managers first: their npm shims resolve inside the manager's
        // own tree, node_modules and all, but the pin still owns the version.
        for marker in versionManagerMarkers where path.contains(marker) { return .versionManager }
        // Check node_modules before Homebrew: `brew install node` puts global
        // npm packages under /opt/homebrew/lib/node_modules/...
        if let range = path.range(of: "/node_modules/") { return .packageManager(root: String(path[..<range.lowerBound])) }
        for prefix in ["/opt/homebrew/", "/usr/local/Cellar/", "/usr/local/Homebrew/"] where path.hasPrefix(prefix) {
            return .homebrew(prefix: prefix)
        }
        guard !path.contains(".app/"), !path.hasSuffix(".app") else { return .unknown }
        let directory = (path as NSString).deletingLastPathComponent
        let home = (NSHomeDirectory() as NSString).resolvingSymlinksInPath
        let homePrefix = home.hasSuffix("/") ? home : home + "/"
        if fileManager.isWritableFile(atPath: directory), path.hasPrefix(homePrefix) { return .standalone }
        return .unknown
    }
}

/// Fixed public metadata sources. No command, download URL or credential is
/// supplied by a feed or selected by a client.
public struct ReleaseSource: Hashable, Sendable {
    public enum Format: Hashable, Sendable {
        case json, text, formula, cask
        case appBundleYAML(bundleID: String, fallbackCask: String)
    }
    public var bundleID: String? {
        guard case let .appBundleYAML(id, _) = format else { return nil }
        return id
    }

    #if arch(arm64)
    private static let macPlatform = "darwin-aarch64"
    #else
    private static let macPlatform = "darwin-x86_64"
    #endif
    public let endpoint: String
    public let format: Format

    public static let sources: [String: ReleaseSource] = [
        "claude": ReleaseSource(endpoint: "https://registry.npmjs.org/@anthropic-ai/claude-code/latest", format: .json),
        "codex": ReleaseSource(endpoint: "https://registry.npmjs.org/@openai/codex/latest", format: .json),
        "pi": ReleaseSource(endpoint: "https://registry.npmjs.org/@earendil-works/pi-coding-agent/latest", format: .json),
        "opencode": ReleaseSource(endpoint: "https://registry.npmjs.org/opencode-ai/latest", format: .json),
        "antigravity": ReleaseSource(endpoint: "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/darwin_arm64.json", format: .json),
        "kiro": ReleaseSource(endpoint: "https://prod.download.cli.kiro.dev/stable/latest/manifest.json", format: .json),
        "devin": ReleaseSource(endpoint: "https://static.devin.ai/cli/current/manifest.json", format: .json),
        "zcode": ReleaseSource(
            endpoint: "https://zcode.z.ai/api/v1/releases/electron/manifest?platform=\(macPlatform)&channel=1",
            format: .appBundleYAML(bundleID: "dev.zcode.app", fallbackCask: "https://formulae.brew.sh/api/cask/zcode.json")),
        "grok": ReleaseSource(endpoint: "https://x.ai/cli/stable", format: .text),
        "kimi": ReleaseSource(endpoint: "https://cdn.kimi.com/kimi-code/latest", format: .text),
    ]

    /// Only use built-in package identifiers for public lookups, even when an
    /// online signed manifest has changed the commands for a setup plan.
    public static func resolve(_ driver: String, ownership: InstallOwnership?) -> ReleaseSource? {
        guard let fallback = sources[driver], fallback.bundleID == nil,
              let entry = ProviderManifest.entry(for: driver) else { return sources[driver] }
        switch ownership {
        case .homebrew:
            guard let command = entry.homebrewUpdateCommand, let token = command.split(separator: " ").last else { return nil }
            let cask = command.contains("--cask")
            let kind = cask ? "cask" : "formula"
            return ReleaseSource(endpoint: "https://formulae.brew.sh/api/\(kind)/\(token).json", format: cask ? .cask : .formula)
        case .packageManager:
            guard let package = entry.npmPackage else { return nil }
            return ReleaseSource(endpoint: "https://registry.npmjs.org/\(package)/latest", format: .json)
        default:
            return fallback
        }
    }
}
