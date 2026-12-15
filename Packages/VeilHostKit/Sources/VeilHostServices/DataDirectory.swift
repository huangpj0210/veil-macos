import Foundation

/// The host's data directory layout (§6.5). Every entry under the root is
/// named here, so new host state cannot appear without deciding who may read it.
struct DataDirectory: Sendable {
    static let database = "host.sqlite"
    static let lock = "host.lock"
    static let blobs = "blobs"
    static let agents = "agents"
    static let skills = "skills"
    static let runtimeSecrets = "runtime-secrets"
    static let scratch = "scratch"
    static let traces = "logs/traces"
    static let browserLog = "logs/veil-browser.log"
    static let development = "run/development"
    static let inboundMCPDiscovery = "run/inbound-mcp.json"
    static let browserProfiles = "browser-profiles"
    static let downloads = "downloads"
    static let webhookSecret = "webhook-secret"
    static let waitJobs = "wait-jobs.json"
    static let guardrails = "guardrails.json"

    /// Artifacts made for the person (browser downloads and recordings). The
    /// rest of the root is host state: the database, secrets, isolated agent
    /// homes and browser profiles, which a message must never carry to an agent.
    static let attachableEntries = [downloads]

    let root: String

    init(_ root: String) { self.root = root }

    func path(_ entry: String) -> String { (root as NSString).appendingPathComponent(entry) }

    /// Whether a local client may attach a file at this symlink-resolved path.
    func permitsAttachment(resolvedPath path: String) -> Bool {
        let resolvedRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        guard path == resolvedRoot || path.hasPrefix(resolvedRoot + "/") else { return true }
        return Self.attachableEntries.contains { path.hasPrefix(resolvedRoot + "/" + $0 + "/") }
    }
}
