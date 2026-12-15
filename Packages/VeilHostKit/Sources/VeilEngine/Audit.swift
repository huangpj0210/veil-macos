import Foundation
import GRDB
import VeilProtocol

public enum LocalEntryPoint: String, Sendable { case local, mac, cli, notification }

extension EngineStore {
    /// APR-05. The source is bounded metadata, never a copy of a command,
    /// an answer, a file name, a browser URL, or an agent-supplied label.
    static func commandSummary(_ command: String?) -> String {
        guard let command, !command.isEmpty else { return "" }
        let words = command.split(whereSeparator: \.isWhitespace)
        let tools = ["git", "swift", "xcodebuild", "make", "cargo", "npm", "pnpm", "bun", "python3", "go",
                     "bash", "sh", "zsh", "node", "ls", "cat", "rg", "grep", "rm", "mv", "cp", "mkdir", "curl"]
        guard let name = words.first.map(String.init), tools.contains(name) else { return "…" }
        var summary = name
        let actions: [String: Set<String>] = [
            "git": ["status", "log", "diff", "fetch", "add", "commit", "push", "reset", "branch", "checkout", "merge", "rebase"],
            "swift": ["test", "build", "package", "run"], "cargo": ["test", "build", "run", "check"],
            "make": ["build", "test", "check", "clean"]
        ]
        if words.count > 1, actions[name]?.contains(String(words[1])) == true { summary += " " + words[1] }
        return summary == command ? summary : summary + " …"
    }

    static func audit(_ payload: EventPayload, seq: UInt64, envelope: CommandEnvelope, db: Database) throws {
        var entry = VPAuditEntry()
        switch payload {
        case let .request(request):
            guard request.status != .open else { return }
            let prior = try String.fetchOne(db, sql: "SELECT status FROM request WHERE id = ?", arguments: [request.id.rawValue])
            guard prior == nil || prior == RequestStatus.open.rawValue else { return }
            entry.threadID = request.threadID.rawValue
            entry.requestID = request.id.rawValue
            entry.kind = request.kind.rawValue
            entry.risk = request.risk.rawValue
            entry.commandSummary = commandSummary(request.command)
            entry.outcome = request.resolution?.decision.kind.rawValue ?? request.status.rawValue
        case let .browserSpace(space):
            let before = try Data.fetchOne(db, sql: "SELECT data FROM browser_space WHERE thread_id = ?",
                                           arguments: [space.threadID.rawValue])
            let previous = try before.map { try decode(BrowserSpaceRecord.self, $0).controller } ?? .none
            guard previous != space.controller else { return }
            entry.kind = "browserControl"
            entry.threadID = space.threadID.rawValue
            entry.previous = label(previous)
            entry.outcome = label(space.controller)
        case let .mobileControl(record):
            guard record.previous != record.outcome else { return }
            entry.kind = "deviceControl"
            entry.threadID = record.threadID?.rawValue ?? ""
            entry.previous = record.previous
            entry.outcome = record.outcome
        default:
            return
        }
        entry.seq = seq
        entry.timeMs = Int64(envelope.issuedAt.timeIntervalSince1970 * 1000)
        entry.source = switch envelope.origin {
        case .local: envelope.entryPoint.rawValue
        case .agent: "agent"
        case .system: "system"
        }
        try db.execute(sql: "INSERT INTO audit_entry (seq, data) VALUES (?, ?)", arguments: [seq, try entry.serializedData()])
    }

    private static func label(_ control: BrowserController) -> String {
        switch control {
        case .none: "none"
        case .agent: "agent"
        case let .human(hold): hold.rawValue
        }
    }

    public func auditEntries(before: UInt64, limit: UInt32) throws -> VPAuditPage {
        let count = limit == 0 ? 100 : min(Int(limit), 500)
        return try pool.read { db in
            let data = try Data.fetchAll(db, sql: "SELECT data FROM audit_entry WHERE seq < ? ORDER BY seq DESC LIMIT ?",
                                         arguments: [before == 0 ? Int64.max : Int64(clamping: before), count + 1])
            var page = VPAuditPage()
            page.entries = try data.prefix(count).map { try VPAuditEntry(serializedBytes: $0) }
            if data.count > count { page.next = page.entries.last?.seq ?? 0 }
            return page
        }
    }
}
