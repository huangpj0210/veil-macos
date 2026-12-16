import Foundation
import VeilProtocol

/// Compact, safe chat-card preview model parsed from a Git or Docker command item.
public struct OperationPreview: Identifiable, Sendable, Equatable {
    public let id: String
    public let family: String
    public let action: String
    public let headline: String
    public let details: [String]
    public let failed: Bool
    public let running: Bool
    public let revision: String?

    public init?(item: VPItem) {
        guard item.kind == .command, let parsed = Self.parseCommand(item.command.command) else { return nil }

        let lines = Self.cleanOutputLines(item.command.outputSummary)
        let exitCode: Int32? = item.command.hasExitCode ? item.command.exitCode : nil
        let nonZeroExit = (exitCode ?? 0) != 0
        let statusFailed = item.status == .failed || item.status == .declined || item.status == .interrupted

        let outputFailed: Bool
        if item.status == .inProgress && !nonZeroExit {
            outputFailed = false
        } else if !item.command.hasExitCode {
            outputFailed = Self.outputShowsFailure(lines, parsed: parsed)
        } else {
            outputFailed = Self.outputShowsHardConflict(lines, parsed: parsed)
        }

        let isFailed = statusFailed || nonZeroExit || outputFailed
        let isRunning = item.status == .inProgress && !isFailed

        self.id = item.id
        self.family = parsed.family.rawValue
        self.action = parsed.action
        self.failed = isFailed
        self.running = isRunning

        if isRunning {
            self.headline = "Running \(parsed.family.cmd) \(parsed.action)"; self.details = []; self.revision = nil; return
        }
        if item.status == .declined || item.status == .interrupted {
            self.headline = "\(parsed.family.rawValue) \(parsed.action) \(item.status == .declined ? "declined" : "interrupted")"
            self.details = []; self.revision = nil; return
        }

        let summary: Summary = switch parsed.family {
        case .git: isFailed ? Self.gitFailure(parsed.action, lines, exitCode) : Self.gitSuccess(parsed.action, lines)
        case .docker: isFailed ? Self.dockerFailure(parsed.action, lines, exitCode) : Self.dockerSuccess(parsed.action, lines)
        }

        self.headline = Self.sanitize(summary.headline, limit: 120)
        self.details = Array(summary.details.map { Self.sanitize($0, limit: 120) }.filter { !$0.isEmpty }.prefix(5))
        self.revision = summary.revision
    }
}

// MARK: - Command Parsing

private extension OperationPreview {
    enum Family: String {
        case git = "Git", docker = "Docker"
        var cmd: String { self == .git ? "git" : "docker" }
    }

    struct ParsedCommand { let family: Family; let action: String }

    struct Summary {
        let headline: String; let details: [String]; let revision: String?
        init(_ headline: String, details: [String] = [], revision: String? = nil) {
            self.headline = headline; self.details = details; self.revision = revision
        }
    }

    static let shells: Set<String> = ["sh", "bash", "zsh", "fish"]
    static let gitValueFlags: Set<String> = ["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--super-prefix", "--config-env"]
    static let gitBoolFlags: Set<String> = [
        "-p", "--paginate", "-P", "--no-pager", "--bare", "--no-replace-objects", "--literal-pathspecs",
        "--glob-pathspecs", "--noglob-pathspecs", "--icase-pathspecs", "--no-optional-locks", "--no-advice", "--no-lazy-fetch",
    ]
    static let dockerValueFlags: Set<String> = ["-H", "--host", "-c", "--context", "-l", "--log-level", "--config", "--tlscacert", "--tlscert", "--tlskey"]
    static let dockerBoolFlags: Set<String> = ["-D", "--debug", "--tls", "--tlsverify"]
    static let composeValueFlags: Set<String> = ["-f", "--file", "-p", "--project-name", "--project-directory", "--project-dir", "--env-file", "--profile", "--ansi", "--progress", "--parallel", "-H", "--host"]
    static let composeBoolFlags: Set<String> = ["--compatibility", "--dry-run", "--all-resources"]
    static let dockerMgmt: Set<String> = [
        "compose", "container", "image", "volume", "network", "system", "builder", "buildx",
        "context", "manifest", "plugin", "secret", "config", "service", "stack", "swarm", "node",
    ]
    static let gitSensitive: Set<String> = ["config", "credential", "credential-store", "credential-cache", "credential-osxkeychain", "send-email"]
    static let dockerSensitive: Set<String> = [
        "logs", "compose logs", "container logs", "service logs",
        "inspect", "container inspect", "image inspect", "volume inspect", "network inspect",
        "node inspect", "service inspect", "secret inspect", "config inspect", "context inspect", "plugin inspect",
        "exec", "compose exec", "container exec", "compose config", "login", "secret", "config",
    ]

    static func parseCommand(_ raw: String) -> ParsedCommand? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let initial = tokenizeSimple(trimmed), let unwrapped = unwrapShell(initial, depth: 0) else { return nil }
        let tokens = stripLeadingEnv(unwrapped)
        guard let executable = tokens.first else { return nil }
        let args = Array(tokens.dropFirst())

        switch basename(executable) {
        case "git":
            guard let (sub, _) = extractSubcommand(args, valueFlags: gitValueFlags, boolFlags: gitBoolFlags, attachedShort: ["-C", "-c"], extraEquals: ["--exec-path"]) else { return nil }
            return ParsedCommand(family: .git, action: sub)
        case "docker":
            guard let (sub, rest) = extractSubcommand(args, valueFlags: dockerValueFlags, boolFlags: dockerBoolFlags) else { return nil }
            if sub == "compose" {
                guard let (csub, _) = extractSubcommand(rest, valueFlags: composeValueFlags, boolFlags: composeBoolFlags) else { return nil }
                return ParsedCommand(family: .docker, action: "compose \(csub)")
            }
            if dockerMgmt.contains(sub), let nested = firstSubcommand(in: rest) {
                return ParsedCommand(family: .docker, action: "\(sub) \(nested)")
            }
            return ParsedCommand(family: .docker, action: sub)
        case "docker-compose":
            guard let (csub, _) = extractSubcommand(args, valueFlags: composeValueFlags, boolFlags: composeBoolFlags) else { return nil }
            return ParsedCommand(family: .docker, action: "compose \(csub)")
        default:
            return nil
        }
    }

    static func unwrapShell(_ tokens: [String], depth: Int) -> [String]? {
        guard depth < 2 else { return tokens }
        let s = stripLeadingEnv(tokens)
        guard s.count == 3, shells.contains(basename(s[0])), s[1].hasPrefix("-"), !s[1].hasPrefix("--"),
              s[1].count >= 2, s[1].dropFirst().contains(Character("c")), s[1].dropFirst().allSatisfy({ $0.isASCII && $0.isLetter }) else {
            return tokens
        }
        let inner = s[2].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !inner.isEmpty, let innerTokens = tokenizeSimple(inner) else { return nil }
        return unwrapShell(innerTokens, depth: depth + 1)
    }

    static func stripLeadingEnv(_ tokens: [String]) -> [String] {
        var i = 0
        if i < tokens.count && basename(tokens[i]) == "env" { i += 1 }
        while i < tokens.count && isEnvAssignment(tokens[i]) { i += 1 }
        return Array(tokens[i...])
    }

    static func isEnvAssignment(_ tok: String) -> Bool {
        guard let eq = tok.firstIndex(of: "="), eq > tok.startIndex else { return false }
        let name = tok[..<eq]
        guard let first = name.first, first.isASCII && (first.isLetter || first == "_") else { return false }
        return name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    static func basename(_ tok: String) -> String {
        (tok.lastIndex(of: "/").map { String(tok[tok.index(after: $0)...]) } ?? tok).lowercased()
    }

    static func extractSubcommand(
        _ args: [String], valueFlags: Set<String>, boolFlags: Set<String>,
        attachedShort: [String] = [], extraEquals: Set<String> = []
    ) -> (String, [String])? {
        var i = 0
        while i < args.count {
            let tok = args[i]
            if tok == "--version" || tok == "-v" { return ("version", []) }
            if tok == "--help" || tok == "-h" { return nil }
            if valueFlags.contains(tok) { i += 2; continue }
            if boolFlags.contains(tok) || attachedShort.contains(where: { tok.hasPrefix($0) && tok.count > $0.count }) { i += 1; continue }
            if tok.hasPrefix("--"), let eq = tok.firstIndex(of: "=") {
                let flag = String(tok[..<eq])
                if valueFlags.contains(flag) || extraEquals.contains(flag) { i += 1; continue }
            }
            if tok.hasPrefix("-") { return nil }
            let sub = tok.lowercased()
            return isValidSubcommand(sub) ? (sub, Array(args[(i + 1)...])) : nil
        }
        return nil
    }

    static func firstSubcommand(in args: [String]) -> String? {
        for tok in args {
            if tok == "--help" || tok == "-h" { return nil }
            if tok.hasPrefix("-") { continue }
            let lower = tok.lowercased()
            return isValidSubcommand(lower) ? lower : nil
        }
        return nil
    }

    static func isValidSubcommand(_ tok: String) -> Bool {
        guard let first = tok.first, first.isASCII && first.isLetter else { return false }
        return tok.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    /// Tokenizes a single simple shell command. Rejects compound operators, pipes,
    /// redirects, subshells, command substitution, multiline scripts, and unclosed quotes.
    static func tokenizeSimple(_ input: String) -> [String]? {
        var tokens: [String] = [], cur = "", hasCur = false, quote: Character? = nil
        var i = input.startIndex
        while i < input.endIndex {
            let ch = input[i], next = input.index(after: i)
            if quote == nil {
                if ch == "\n" || ch == "\r" || ";|&><()`".contains(ch) { return nil }
                if ch == " " || ch == "\t" {
                    if hasCur { tokens.append(cur); cur = ""; hasCur = false }
                    i = next; continue
                }
                if ch == "'" || ch == "\"" { quote = ch; hasCur = true; i = next; continue }
                if ch == "\\" {
                    guard next < input.endIndex, input[next] != "\n", input[next] != "\r" else { return nil }
                    cur.append(input[next]); hasCur = true; i = input.index(after: next); continue
                }
                cur.append(ch); hasCur = true; i = next
            } else if quote == "'" {
                if ch == "'" { quote = nil } else { cur.append(ch) }
                i = next
            } else {
                if ch == "\"" { quote = nil; i = next; continue }
                if ch == "`" || (ch == "$" && next < input.endIndex && input[next] == "(") { return nil }
                if ch == "\\" && next < input.endIndex {
                    let esc = input[next]
                    if "\"\\$`".contains(esc) { cur.append(esc) } else { cur.append(ch); cur.append(esc) }
                    i = input.index(after: next); continue
                }
                cur.append(ch); i = next
            }
        }
        guard quote == nil else { return nil }
        if hasCur { tokens.append(cur) }
        return tokens.isEmpty ? nil : tokens
    }
    // MARK: - Failure Detection

    static func outputShowsHardConflict(_ lines: [String], parsed: ParsedCommand) -> Bool {
        guard parsed.family == .git, ["merge", "pull", "rebase", "cherry-pick"].contains(parsed.action) else { return false }
        return !extractConflictFiles(lines).isEmpty || lines.contains { $0.localizedCaseInsensitiveContains("Automatic merge failed") }
    }

    static func outputShowsFailure(_ lines: [String], parsed: ParsedCommand) -> Bool {
        guard !lines.isEmpty else { return false }
        if outputShowsHardConflict(lines, parsed: parsed) || isCommandNotFound(lines) { return true }
        if parsed.family == .docker { return isDockerDaemonUnreachable(lines) || lines.contains { isDockerCLIError($0, action: parsed.action) } }
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("fatal:") || t.hasPrefix("error:") { return true }
            if ["log", "diff", "show"].contains(parsed.action) { continue }
            if t.hasPrefix("! [rejected]") || t.hasPrefix("! [remote rejected]") { return true }
            if parsed.action == "commit" && t.lowercased().contains("nothing to commit") { return true }
        }
        return false
    }

    static func isDockerDaemonUnreachable(_ lines: [String]) -> Bool {
        lines.contains {
            let l = $0.lowercased()
            return l.contains("cannot connect to the docker daemon") || l.contains("is the docker daemon running")
                || l.contains("failed to connect to the docker api") || l.contains("docker daemon is not running")
                || l.contains("the docker engine must be running")
                || l.contains("permission denied while trying to connect to the docker daemon socket")
                || (l.contains("error during connect") && (l.contains("docker.sock") || l.contains("connection refused") || l.contains("no such file or directory")))
                || (l.contains("dial unix") && l.contains("docker.sock"))
        }
    }

    static func isCommandNotFound(_ lines: [String]) -> Bool {
        lines.contains {
            let l = $0.lowercased()
            return l.contains("command not found") || l.contains("no such file or directory: git") || l.contains("no such file or directory: docker")
        }
    }

    static func isDockerCLIError(_ line: String, action: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces), l = t.lowercased()
        let prefixes = [
            "error response from daemon:", "error from daemon:", "docker: error", "error: failed to solve",
            "no configuration file provided", "unable to prepare context:", "error during connect:",
            "cannot connect to the docker daemon", "failed to connect to the docker api",
            "permission denied while trying to connect to the docker daemon",
        ]
        if prefixes.contains(where: { l.hasPrefix($0) }) { return true }
        if !dockerSensitive.contains(action) && action != "run" && (t.hasPrefix("ERROR:") || isBuildKitError(t)) { return true }
        return l.contains("error response from daemon:") || l.contains("pull access denied")
            || l.contains("manifest unknown") || l.contains("oci runtime exec failed") || l.contains("port is already allocated")
    }

    static func isBuildKitError(_ line: String) -> Bool {
        guard line.hasPrefix("#"), let sp = line.firstIndex(of: " ") else { return false }
        let num = line[line.index(after: line.startIndex)..<sp]
        return !num.isEmpty && num.allSatisfy(\.isNumber) && line[line.index(after: sp)...].trimmingCharacters(in: .whitespaces).hasPrefix("ERROR:")
    }
    // MARK: - Git Summarizers

    static func gitFailure(_ action: String, _ lines: [String], _ exitCode: Int32?) -> Summary {
        if isCommandNotFound(lines) { return Summary("Git CLI not found") }
        let conflicts = extractConflictFiles(lines)
        if !conflicts.isEmpty || lines.contains(where: { $0.localizedCaseInsensitiveContains("Automatic merge failed") }) {
            let headline = conflicts.count == 1 ? "Merge conflict · \(conflicts[0])" : (conflicts.count > 1 ? "Merge conflict · \(conflicts.count) files" : "Merge conflict")
            return Summary(headline, details: conflicts.isEmpty ? ["Automatic merge failed"] : conflicts)
        }
        if action == "commit", let line = lines.first(where: { let l = $0.lowercased(); return l.contains("nothing to commit") || l.contains("nothing added to commit") }) {
            return Summary("Nothing to commit", details: [line])
        }
        if action == "push" {
            let rejected = lines.map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.hasPrefix("! [rejected]") || $0.hasPrefix("! [remote rejected]") }.map(collapseSpaces)
            if let first = rejected.first {
                let err = lines.first { let t = $0.trimmingCharacters(in: .whitespaces); return t.hasPrefix("error:") || t.hasPrefix("fatal:") }
                return Summary("Push rejected · \(first)", details: Array((rejected.dropFirst() + (err.map { [$0] } ?? [])).prefix(3)))
            }
        }
        if gitSensitive.contains(action) { return Summary(defaultFailure(.git, action, exitCode)) }
        let errs = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("fatal:") || $0.hasPrefix("error:") || $0.hasPrefix("CONFLICT") }
        if let first = errs.first {
            let cleaned = stripPrefix(first, ["fatal:", "error:"])
            return Summary(cleaned.isEmpty ? first : cleaned, details: Array(errs.dropFirst().prefix(3)))
        }
        return Summary(defaultFailure(.git, action, exitCode))
    }

    static func gitSuccess(_ action: String, _ lines: [String]) -> Summary {
        if gitSensitive.contains(action) { return Summary("Git \(action) completed") }
        switch action {
        case "status": return gitStatus(lines)
        case "log": return gitLog(lines)
        case "commit": return gitCommit(lines)
        case "branch": return gitBranch(lines)
        case "switch", "checkout": return gitSwitch(action, lines)
        case "diff": return gitDiff(lines)
        case "merge": return gitMerge(lines)
        case "push": return gitPush(lines)
        case "pull": return gitPull(lines)
        case "fetch": return gitFetch(lines)
        case "rebase":
            return Summary(lines.map { $0.trimmingCharacters(in: .whitespaces) }.first { $0.hasPrefix("Successfully rebased") || $0.localizedCaseInsensitiveContains("is up to date") } ?? "Rebase completed")
        case "cherry-pick": return gitCommit(lines, fallback: "Cherry-pick completed")
        case "stash":
            let stashes = lines.filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("stash@{") }
            if !stashes.isEmpty { return Summary("\(stashes.count) \(stashes.count == 1 ? "stash" : "stashes")", details: Array(stashes.prefix(5))) }
            if let first = lines.first?.trimmingCharacters(in: .whitespaces) { return Summary(first, revision: extractHashInParens(first)) }
            return Summary("Stash updated")
        case "reset":
            guard let line = lines.first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("HEAD is now at ") }) else { return Summary("Reset completed") }
            let t = line.trimmingCharacters(in: .whitespaces), rest = String(t.dropFirst("HEAD is now at ".count))
            if let e = parseOneline(rest) { return Summary("HEAD at \(e.hash) \(e.subject)", revision: e.hash) }
            return Summary(t)
        case "rev-parse":
            guard let first = lines.first?.trimmingCharacters(in: .whitespaces), !first.isEmpty else { return Summary("rev-parse completed") }
            return isHexHash(first) ? Summary(shortHash(first), revision: shortHash(first)) : Summary(first)
        case "tag":
            let tags = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return tags.isEmpty ? Summary("Tag updated") : (tags.count == 1 ? Summary(tags[0]) : Summary("\(tags.count) tags", details: Array(tags.prefix(5))))
        case "version": return Summary(lines.first ?? "git version")
        case "show":
            let log = gitLog(lines)
            let stat = lines.last { isStatSummary($0.trimmingCharacters(in: .whitespaces)) }?.trimmingCharacters(in: .whitespaces)
            return Summary(log.headline, details: stat.map { [$0] } ?? [], revision: log.revision)
        case "add": return Summary("Staged changes")
        case "restore": return Summary("Restored paths")
        case "init": return Summary(lines.first ?? "Initialized repository")
        case "clone": return Summary("Cloned repository")
        default: return Summary("Git \(action) completed")
        }
    }

    static func gitStatus(_ lines: [String]) -> Summary {
        var branch: String?, tracking: String?, revision: String?, longSection: String?
        var staged = 0, modified = 0, untracked = 0, conflicts = 0, shortEntries = 0, longChanged = 0, cleanMsg = false

        for raw in lines {
            let t = raw.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { continue }
            if t.hasPrefix("## ") {
                let h = parseShortBranchHeader(String(t.dropFirst(3)).trimmingCharacters(in: .whitespaces))
                branch = h.branch; tracking = h.tracking
            } else if t.hasPrefix("# branch.head ") {
                let name = String(t.dropFirst(14)).trimmingCharacters(in: .whitespaces)
                branch = name == "(detached)" ? "detached HEAD" : name
            } else if t.hasPrefix("# branch.oid ") {
                let oid = String(t.dropFirst(13)).trimmingCharacters(in: .whitespaces)
                if isHexHash(oid) { revision = shortHash(oid) }
            } else if t.hasPrefix("# branch.ab ") {
                let p = t.dropFirst(12).split(separator: " ")
                if p.count == 2 {
                    let a = Int(p[0].dropFirst()) ?? 0, b = Int(p[1].dropFirst()) ?? 0
                    let items = [a > 0 ? "ahead \(a)" : nil, b > 0 ? "behind \(b)" : nil].compactMap { $0 }
                    if !items.isEmpty { tracking = items.joined(separator: ", ") }
                }
            } else if t.hasPrefix("# ") {
                continue
            } else if t.hasPrefix("1 ") || t.hasPrefix("2 ") {
                let p = t.split(separator: " ", maxSplits: 2)
                if p.count >= 2 && p[1].count == 2 {
                    let xy = Array(p[1]); shortEntries += 1
                    if xy[0] != "." { staged += 1 }; if xy[1] != "." { modified += 1 }
                }
            } else if t.hasPrefix("u ") { shortEntries += 1; conflicts += 1 }
            else if t.hasPrefix("? ") { shortEntries += 1; untracked += 1 }
            else if t.hasPrefix("On branch ") { branch = String(t.dropFirst(10)).trimmingCharacters(in: .whitespaces) }
            else if t.hasPrefix("HEAD detached at ") || t.hasPrefix("HEAD detached from ") {
                branch = "detached HEAD"
                if let ref = t.split(separator: " ").last.map(String.init), isHexHash(ref) { revision = shortHash(ref) }
            } else if t.localizedCaseInsensitiveContains("nothing to commit") { cleanMsg = true }
            else if t.hasPrefix("Your branch is ahead of ") || t.hasPrefix("Your branch is behind ") || t.hasPrefix("Your branch and ") { tracking = t }
            else if let sec = ["Changes to be committed:": "staged", "Changes not staged for commit:": "modified", "Untracked files:": "untracked", "Unmerged paths:": "conflicts"][t] {
                longSection = sec
            } else if let (x, y) = parseShortStatusCode(raw) {
                shortEntries += 1
                if x == "U" || y == "U" || (x == "A" && y == "A") || (x == "D" && y == "D") { conflicts += 1 }
                else if x == "?" && y == "?" { untracked += 1 }
                else { if !" ?!".contains(x) { staged += 1 }; if !" ?!".contains(y) { modified += 1 } }
            } else if let sec = longSection, !t.hasPrefix("(use \"git "), !t.hasPrefix("no changes added"), !t.hasPrefix("nothing added to commit") {
                longChanged += 1
                if sec == "staged" { staged += 1 } else if sec == "modified" { modified += 1 }
                else if sec == "untracked" { untracked += 1 } else if sec == "conflicts" { conflicts += 1 }
            }
        }

        let total = max(shortEntries, longChanged)
        let details = [
            tracking,
            conflicts > 0 ? "\(conflicts) \(conflicts == 1 ? "conflict" : "conflicts")" : nil,
            staged > 0 ? "\(staged) staged" : nil,
            modified > 0 ? "\(modified) modified" : nil,
            untracked > 0 ? "\(untracked) untracked" : nil,
        ].compactMap { $0 }.filter { !$0.isEmpty }

        let headline: String
        if let branch, !branch.isEmpty {
            headline = total == 0 ? "\(branch) · clean"
                : (conflicts > 0 ? "\(branch) · \(total) changed (\(conflicts) \(conflicts == 1 ? "conflict" : "conflicts"))" : "\(branch) · \(total) changed")
        } else {
            headline = (total == 0 || cleanMsg) ? "Working tree clean" : "\(total) changed"
        }
        return Summary(headline, details: details, revision: revision)
    }

    static func parseShortBranchHeader(_ header: String) -> (branch: String, tracking: String?) {
        var work = header, tracking: String?
        if let open = work.lastIndex(of: "["), work.hasSuffix("]") {
            let inside = String(work[work.index(after: open)..<work.index(before: work.endIndex)]).trimmingCharacters(in: .whitespaces)
            if !inside.isEmpty { tracking = inside }
            work = String(work[..<open]).trimmingCharacters(in: .whitespaces)
        }
        for p in ["No commits yet on ", "Initial commit on "] where work.hasPrefix(p) {
            let n = String(work.dropFirst(p.count)).trimmingCharacters(in: .whitespaces); return (n.isEmpty ? "HEAD" : n, tracking)
        }
        if work.hasPrefix("HEAD (no branch)") { return ("detached HEAD", tracking) }
        if let dots = work.range(of: "...") {
            let b = String(work[..<dots.lowerBound]).trimmingCharacters(in: .whitespaces); return (b.isEmpty ? "HEAD" : b, tracking)
        }
        return (work.isEmpty ? "HEAD" : work, tracking)
    }

    static func parseShortStatusCode(_ raw: String) -> (Character, Character)? {
        let c = Array(raw)
        guard c.count >= 4, c[2] == " ", " MTADRCU?!".contains(c[0]), " MTADRCU?!".contains(c[1]), !(c[0] == " " && c[1] == " ") else { return nil }
        return (c[0], c[1])
    }

    static func gitLog(_ lines: [String]) -> Summary {
        var entries: [(hash: String, subject: String)] = lines.compactMap { parseOneline($0.trimmingCharacters(in: .whitespaces)) }
        if entries.isEmpty {
            var curHash: String?, awaiting = false
            for line in lines {
                let t = line.trimmingCharacters(in: .whitespaces)
                if t.hasPrefix("commit ") {
                    let tok = t.dropFirst("commit ".count).split(separator: " ").first.map(String.init) ?? ""
                    if isHexHash(tok) { curHash = shortHash(tok); awaiting = true }
                } else if awaiting && !t.isEmpty && !t.hasPrefix("Author:") && !t.hasPrefix("Date:") && !t.hasPrefix("Merge:") {
                    if let h = curHash { entries.append((h, t)); awaiting = false }
                }
            }
            if entries.isEmpty, let h = curHash { entries.append((h, "")) }
        }
        guard let first = entries.first else { return Summary(lines.isEmpty ? "No commits" : "Git log") }
        let firstText = first.subject.isEmpty ? first.hash : "\(first.hash) \(first.subject)"
        if entries.count == 1 { return Summary(firstText, revision: first.hash) }
        let details = entries.prefix(5).map { $0.subject.isEmpty ? $0.hash : "\($0.hash) \($0.subject)" }
        return Summary("\(entries.count) commits · \(firstText)", details: details, revision: first.hash)
    }

    static func parseOneline(_ line: String) -> (hash: String, subject: String)? {
        guard let sp = line.firstIndex(of: " ") else { return nil }
        let tok = String(line[..<sp])
        guard isHexHash(tok) else { return nil }
        let subj = String(line[line.index(after: sp)...]).trimmingCharacters(in: .whitespaces)
        return subj.isEmpty ? nil : (shortHash(tok), subj)
    }

    static func gitCommit(_ lines: [String], fallback: String = "Committed") -> Summary {
        var branch: String?, rev: String?, subj: String?, stat: String?
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if rev == nil, let p = parseCommitHeader(t) { branch = p.branch; rev = p.hash; subj = p.subject; continue }
            if stat == nil && isStatSummary(t) { stat = t }
        }
        let details = stat.map { [$0] } ?? []
        guard let rev else { return Summary(stat ?? fallback, details: details) }
        let title = (subj?.isEmpty == false) ? "\(rev) \(subj ?? "")" : rev
        return Summary((branch?.isEmpty == false) ? "\(branch ?? "") · \(title)" : title, details: details, revision: rev)
    }

    static func parseCommitHeader(_ line: String) -> (branch: String, hash: String, subject: String)? {
        guard line.hasPrefix("["), let close = line.firstIndex(of: "]") else { return nil }
        let toks = line[line.index(after: line.startIndex)..<close].split(separator: " ").map(String.init)
        guard toks.count >= 2, let last = toks.last, isHexHash(last) else { return nil }
        let branch = toks.dropLast().filter { $0 != "(root-commit)" }.joined(separator: " ")
        return (branch, shortHash(last), String(line[line.index(after: close)...]).trimmingCharacters(in: .whitespaces))
    }

    static func gitBranch(_ lines: [String]) -> Summary {
        if let del = lines.map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { $0.hasPrefix("Deleted branch ") }) {
            return Summary(del, revision: extractWasHash(del))
        }
        var current: String?, rev: String?, branches: [String] = []
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces); guard !t.isEmpty else { continue }
            if t.hasPrefix("* ") {
                let rest = String(t.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("(HEAD detached") {
                    current = "detached HEAD"; rev = extractTrailingHex(rest); branches.append("* detached HEAD")
                } else {
                    let parts = rest.split(separator: " ").map(String.init)
                    if let name = parts.first {
                        current = name; if parts.count >= 2 && isHexHash(parts[1]) { rev = shortHash(parts[1]) }; branches.append("* \(name)")
                    }
                }
            } else if let name = t.split(separator: " ").first.map(String.init) { branches.append(name) }
        }
        if branches.isEmpty { return Summary("Branch updated") }
        if branches.count == 1, let only = current ?? branches.first { return Summary(only, revision: rev) }
        return Summary(current.map { "\($0) · \(branches.count) branches" } ?? "\(branches.count) branches", details: Array(branches.prefix(5)), revision: rev)
    }

    static func gitSwitch(_ action: String, _ lines: [String]) -> Summary {
        var headline: String?, rev: String?, details: [String] = []
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if let b = extractQuotedAfter(t, "Switched to a new branch ") { headline = "Switched to new branch \(b)" }
            else if let b = extractQuotedAfter(t, "Switched to branch ") ?? extractQuotedAfter(t, "Switched to and reset branch ") { headline = "Switched to \(b)" }
            else if let b = extractQuotedAfter(t, "Already on ") { headline = "Already on \(b)" }
            else if t.hasPrefix("HEAD is now at ") {
                let rest = String(t.dropFirst(15))
                if let e = parseOneline(rest) { rev = e.hash; headline = "HEAD at \(e.hash) \(e.subject)" }
                else { if let tok = rest.split(separator: " ").first.map(String.init), isHexHash(tok) { rev = shortHash(tok) }; headline = t }
            } else if t.hasPrefix("Updated ") && t.contains("path") { headline = t }
            else if t.hasPrefix("Your branch is ") { details.append(t) }
        }
        return Summary(headline ?? (action == "switch" ? "Switched branch" : "Checkout completed"), details: details, revision: rev)
    }

    static func gitDiff(_ lines: [String]) -> Summary {
        guard !lines.isEmpty else { return Summary("No differences") }
        if let stat = lines.last(where: { isStatSummary($0.trimmingCharacters(in: .whitespaces)) }) {
            let fileStats = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.contains(" | ") }.map(collapseSpaces)
            return Summary(stat.trimmingCharacters(in: .whitespaces), details: Array(fileStats.prefix(5)))
        }
        if lines.contains(where: { $0.hasPrefix("diff --git ") }) {
            var files: [String] = [], adds = 0, dels = 0
            for line in lines {
                if line.hasPrefix("diff --git "), let last = line.split(separator: " ").last {
                    files.append(last.hasPrefix("b/") ? String(last.dropFirst(2)) : String(last))
                } else if line.hasPrefix("+") && !line.hasPrefix("+++") { adds += 1 }
                else if line.hasPrefix("-") && !line.hasPrefix("---") { dels += 1 }
            }
            return Summary("\(files.count) \(files.count == 1 ? "file" : "files") changed, +\(adds) -\(dels)", details: Array(files.prefix(5)))
        }
        let nameStatus = lines.compactMap { line -> String? in
            let p = line.split(separator: "\t")
            guard p.count >= 2, p[0].count <= 4, let c = p[0].first, "MADRCUT".contains(c) else { return nil }
            return "\(p[0]) \(p[1])"
        }
        return nameStatus.isEmpty ? Summary("Diff completed") : Summary("\(nameStatus.count) \(nameStatus.count == 1 ? "file" : "files") changed", details: Array(nameStatus.prefix(5)))
    }

    static func gitMerge(_ lines: [String]) -> Summary {
        var rev: String?, rangeText: String?, stat: String?, strategy: String?, ff = false
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.localizedCaseInsensitiveContains("Already up to date") || t.localizedCaseInsensitiveContains("Already up-to-date") { return Summary("Already up to date") }
            if t.hasPrefix("Updating "), let r = extractHashRange(t) { rangeText = "\(r.old)..\(r.new)"; rev = r.new }
            else if t == "Fast-forward" { ff = true }
            else if t.hasPrefix("Merge made by ") { strategy = t }
            else if isStatSummary(t) { stat = t }
        }
        let details = [rangeText, strategy, stat].compactMap { $0 }
        if ff { return Summary(stat.map { "Fast-forward · \($0)" } ?? rev.map { "Fast-forward to \($0)" } ?? "Fast-forward merge", details: details, revision: rev) }
        return Summary(stat.map { "Merged · \($0)" } ?? "Merge completed", details: details, revision: rev)
    }

    static func gitPush(_ lines: [String]) -> Summary {
        if lines.contains(where: { $0.localizedCaseInsensitiveContains("Everything up-to-date") }) { return Summary("Everything up-to-date") }
        return summarizeRefTransfer("Pushed", updates: extractRefUpdates(lines), fallback: "Push completed")
    }

    static func gitPull(_ lines: [String]) -> Summary {
        if lines.contains(where: { $0.localizedCaseInsensitiveContains("Already up to date") || $0.localizedCaseInsensitiveContains("Already up-to-date") }) { return Summary("Already up to date") }
        if let rebased = lines.first(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("Successfully rebased") }) { return Summary(rebased.trimmingCharacters(in: .whitespaces)) }
        let merge = gitMerge(lines)
        if merge.headline != "Merge completed" { return merge }
        return summarizeRefTransfer("Pulled", updates: extractRefUpdates(lines), fallback: "Pull completed")
    }

    static func gitFetch(_ lines: [String]) -> Summary {
        summarizeRefTransfer("Fetched", updates: extractRefUpdates(lines), fallback: lines.isEmpty ? "Already up to date" : "Fetch completed")
    }

    static func summarizeRefTransfer(_ verb: String, updates: [(summary: String, line: String, revision: String?)], fallback: String) -> Summary {
        let rev = updates.compactMap(\.revision).first
        if updates.isEmpty { return Summary(fallback, revision: rev) }
        if updates.count == 1 { return Summary("\(verb) \(updates[0].summary)", details: [updates[0].line], revision: rev) }
        return Summary("\(verb) \(updates.count) refs", details: Array(updates.prefix(5).map(\.line)), revision: rev)
    }

    static func extractRefUpdates(_ lines: [String]) -> [(summary: String, line: String, revision: String?)] {
        lines.compactMap { raw in
            let t = raw.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty, !t.hasPrefix("To "), !t.hasPrefix("From "), !t.hasPrefix("remote:") else { return nil }
            if let arrow = t.range(of: "->") {
                let collapsed = collapseSpaces(t)
                let left = t[..<arrow.lowerBound].split(separator: " ").last.map(String.init) ?? ""
                let right = t[arrow.upperBound...].split(separator: " ").first.map(String.init) ?? ""
                return ((!left.isEmpty && !right.isEmpty) ? "\(left) -> \(right)" : collapsed, collapsed, extractHashRange(collapsed)?.new)
            }
            if t.hasPrefix("- [deleted]") { let c = collapseSpaces(t); return (c, c, nil) }
            return nil
        }
    }

    static func extractConflictFiles(_ lines: [String]) -> [String] {
        lines.compactMap { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("CONFLICT ") || t.hasPrefix("CONFLICT(") else { return nil }
            if let r = t.range(of: "Merge conflict in ") {
                let p = String(t[r.upperBound...]).trimmingCharacters(in: .whitespaces); return p.isEmpty ? nil : p
            }
            if let c = t.firstIndex(of: ":") {
                let rest = String(t[t.index(after: c)...]).trimmingCharacters(in: .whitespaces); return rest.isEmpty ? nil : rest
            }
            return nil
        }
    }
    // MARK: - Docker Summarizers

    static func dockerFailure(_ action: String, _ lines: [String], _ exitCode: Int32?) -> Summary {
        if isDockerDaemonUnreachable(lines) {
            let denied = lines.contains { $0.lowercased().contains("permission denied") }
            return Summary("Docker daemon unreachable", details: [denied ? "Permission denied connecting to Docker socket" : "Cannot connect to the Docker daemon"])
        }
        if isCommandNotFound(lines) { return Summary("Docker CLI not found") }
        var seen: Set<String> = [], errs: [String] = []
        for line in lines where isDockerCLIError(line, action: action) {
            let cleaned = cleanDockerError(line)
            if !cleaned.isEmpty && seen.insert(cleaned).inserted { errs.append(cleaned) }
        }
        if let first = errs.first {
            let isBuild = ["build", "buildx build", "compose build"].contains(action)
            let headline = (isBuild && !first.lowercased().hasPrefix("build failed")) ? "Build failed · \(first)" : first
            return Summary(headline, details: Array(errs.dropFirst().prefix(3)))
        }
        return Summary(defaultFailure(.docker, action, exitCode))
    }

    static func cleanDockerError(_ line: String) -> String {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#"), let sp = text.firstIndex(of: " ") {
            let num = text[text.index(after: text.startIndex)..<sp]
            if !num.isEmpty && num.allSatisfy(\.isNumber) {
                text = String(text[text.index(after: sp)...]).trimmingCharacters(in: .whitespaces)
            }
        }
        let cleaned = stripPrefix(text, ["Error response from daemon:", "Error from daemon:", "ERROR: failed to solve:", "ERROR:", "docker: Error response from daemon:", "docker: "])
        return cleaned.isEmpty ? line : cleaned
    }

    static func dockerSuccess(_ action: String, _ lines: [String]) -> Summary {
        if ["logs", "compose logs", "container logs", "service logs"].contains(action) {
            return Summary(lines.isEmpty ? "No log output" : "Logs captured · \(lines.count) \(lines.count == 1 ? "line" : "lines")")
        }
        if action == "inspect" || action.hasSuffix(" inspect") { return Summary(lines.isEmpty ? "No inspect output" : "Inspect output captured") }
        if ["exec", "compose exec", "container exec"].contains(action) { return Summary("Exec completed") }
        if action == "compose config" { return Summary("Compose config valid") }
        if action == "login" { return Summary(lines.contains { $0.localizedCaseInsensitiveContains("Login Succeeded") } ? "Login succeeded" : "Docker login completed") }
        if dockerSensitive.contains(action) { return Summary("Docker \(action) completed") }

        switch action {
        case "ps", "container ls", "container ps", "compose ps": return dockerPS(lines)
        case "images", "image ls", "compose images": return dockerImages(lines)
        case "build", "buildx build", "compose build": return dockerBuild(lines)
        case "run":
            if let last = lines.last?.trimmingCharacters(in: .whitespaces), last.count == 64, isHexHash(last) {
                return Summary("Started container \(last.prefix(12))")
            }
            return Summary(lines.isEmpty ? "Container run completed" : "Container run completed · \(lines.count) \(lines.count == 1 ? "line" : "lines")")
        case "version", "compose version": return dockerVersion(action, lines)
        case "compose up", "compose down", "compose restart", "compose start", "compose stop", "compose rm", "compose pull":
            return dockerComposeLifecycle(action, lines)
        case "pull":
            let status = lines.map { $0.trimmingCharacters(in: .whitespaces) }.first { $0.hasPrefix("Status: ") }.map { String($0.dropFirst("Status: ".count)) }
            let digest = lines.compactMap(extractDigest).first
            return Summary(status ?? "Image pulled", details: digest.map { [$0] } ?? [])
        case "stop", "start", "restart", "rm":
            let targets = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.contains(where: \.isWhitespace) }
            guard !targets.isEmpty else { return Summary("Docker \(action) completed") }
            let verb = ["stop": "Stopped", "start": "Started", "restart": "Restarted", "rm": "Removed"][action] ?? "Updated"
            return Summary("\(verb) \(targets.count) \(targets.count == 1 ? "container" : "containers")", details: Array(targets.prefix(5)))
        case "info":
            let ver = lines.map { $0.trimmingCharacters(in: .whitespaces) }.first { $0.hasPrefix("Server Version:") }.map { String($0.dropFirst("Server Version:".count)).trimmingCharacters(in: .whitespaces) }
            let stats = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("Containers:") || $0.hasPrefix("Running:") || $0.hasPrefix("Images:") }
            return Summary(ver.map { "Docker \($0)" } ?? "Docker info", details: Array(stats.prefix(5)))
        default: return Summary("Docker \(action) completed")
        }
    }

    static func dockerPS(_ lines: [String]) -> Summary {
        guard !lines.isEmpty else { return Summary("No containers") }
        if let hi = lines.firstIndex(where: { let u = $0.uppercased(); return (u.contains("CONTAINER ID") || u.hasPrefix("NAME")) && u.contains("STATUS") }) {
            let rows = Array(lines[(hi + 1)...])
            guard !rows.isEmpty else { return Summary("No containers") }
            let cols = parseTableColumns(lines[hi])
            var runningCount = 0, details: [String] = []
            for row in rows {
                let f = extractRowFields(row, cols)
                let name = f["NAMES"] ?? f["NAME"] ?? f["SERVICE"] ?? "", image = f["IMAGE"] ?? "", status = f["STATUS"] ?? ""
                if status.lowercased().hasPrefix("up") || status.lowercased().hasPrefix("running") { runningCount += 1 }
                let parts = [name, image, status].filter { !$0.isEmpty }
                if !parts.isEmpty { details.append(parts.joined(separator: " · ")) }
            }
            let word = rows.count == 1 ? "container" : "containers"
            let headline = runningCount == rows.count ? "\(rows.count) \(word) running" : (runningCount > 0 ? "\(rows.count) \(word) · \(runningCount) running" : "\(rows.count) \(word)")
            return Summary(headline, details: Array(details.prefix(5)))
        }
        return hexIDSummary(lines, singular: "container", plural: "containers")
    }

    static func dockerImages(_ lines: [String]) -> Summary {
        guard !lines.isEmpty else { return Summary("No images") }
        if let hi = lines.firstIndex(where: { let u = $0.uppercased(); return u.contains("REPOSITORY") && u.contains("TAG") }) {
            let rows = Array(lines[(hi + 1)...])
            guard !rows.isEmpty else { return Summary("No images") }
            let cols = parseTableColumns(lines[hi])
            let details: [String] = rows.compactMap { row in
                let f = extractRowFields(row, cols), repo = f["REPOSITORY"] ?? "", tag = f["TAG"] ?? "", size = f["SIZE"] ?? ""
                let label = (!repo.isEmpty && !tag.isEmpty && tag != "<none>") ? "\(repo):\(tag)" : repo
                let parts = [label, size].filter { !$0.isEmpty }
                return parts.isEmpty ? nil : parts.joined(separator: " · ")
            }
            return Summary("\(rows.count) \(rows.count == 1 ? "image" : "images")", details: Array(details.prefix(5)))
        }
        return hexIDSummary(lines, singular: "image", plural: "images")
    }

    static func hexIDSummary(_ lines: [String], singular: String, plural: String) -> Summary {
        let ids = lines.compactMap { let t = $0.trimmingCharacters(in: .whitespaces); return (t.count >= 12 && isHexHash(t)) ? String(t.prefix(12)) : nil }
        return Summary("\(lines.count) \(lines.count == 1 ? singular : plural)", details: ids.count == lines.count ? Array(ids.prefix(5)) : [])
    }

    static func dockerBuild(_ lines: [String]) -> Summary {
        var imageName: String?, builtID: String?, digest: String?
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if let r = t.range(of: "naming to ") {
                var n = String(t[r.upperBound...]).split(separator: " ").first.map(String.init) ?? ""
                if n.hasPrefix("docker.io/library/") { n = String(n.dropFirst(18)) }
                if !n.isEmpty { imageName = n }
            } else if t.hasPrefix("Successfully tagged ") {
                let n = String(t.dropFirst(20)).trimmingCharacters(in: .whitespaces); if !n.isEmpty { imageName = n }
            } else if t.hasPrefix("Successfully built ") {
                let id = String(t.dropFirst(19)).trimmingCharacters(in: .whitespaces); if isHexHash(id) { builtID = String(id.prefix(12)) }
            } else if let d = extractDigest(t) { digest = d }
        }
        let details = [digest, imageName != nil ? builtID.map { "image \($0)" } : nil].compactMap { $0 }
        return Summary(imageName.map { "Built \($0)" } ?? builtID.map { "Built image \($0)" } ?? "Image built", details: details)
    }

    static func dockerVersion(_ action: String, _ lines: [String]) -> Summary {
        if lines.count == 1, let first = lines.first { return Summary(first.trimmingCharacters(in: .whitespaces)) }
        var client: String?, server: String?, section = ""
        for line in lines {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("Client:") { section = "client" } else if t.hasPrefix("Server:") { section = "server" }
            else if t.hasPrefix("Version:") {
                let val = String(t.dropFirst(8)).trimmingCharacters(in: .whitespaces)
                if !val.isEmpty { if section == "client" && client == nil { client = val }; if section == "server" && server == nil { server = val } }
            } else if t.lowercased().hasPrefix("docker ") && t.lowercased().contains("version") { return Summary(t) }
        }
        let details = [client.map { "Client \($0)" }, server.map { "Server \($0)" }].compactMap { $0 }
        return Summary((server ?? client).map { "Docker \($0)" } ?? (lines.first ?? "Docker \(action)"), details: details)
    }

    static func dockerComposeLifecycle(_ action: String, _ lines: [String]) -> Summary {
        var resources: [String] = [], containers = 0
        for raw in lines {
            let cleaned = stripComposeGlyphs(raw); guard !cleaned.isEmpty, !cleaned.hasPrefix("[+]") else { continue }
            let trimmed = stripTrailingTiming(cleaned), toks = trimmed.split(separator: " ").map(String.init)
            if toks.count >= 3, ["Container", "Network", "Volume"].contains(toks[0]) {
                if toks[0] == "Container" { containers += 1 }
                resources.append("\(toks[0]) \(toks[1]) · \(toks.dropFirst(2).joined(separator: " "))")
            } else if toks.count >= 2, ["Creating", "Starting", "Stopping", "Removing", "Recreating"].contains(toks[0]) {
                containers += 1; resources.append(trimmed)
            }
        }
        if containers > 0 {
            let verb = ["compose up": "Started", "compose start": "Started", "compose down": "Removed", "compose rm": "Removed",
                        "compose stop": "Stopped", "compose restart": "Restarted", "compose pull": "Pulled"][action] ?? "Updated"
            return Summary("\(verb) \(containers) \(containers == 1 ? "container" : "containers")", details: Array(resources.prefix(5)))
        }
        return resources.isEmpty ? Summary("Docker \(action) completed")
            : Summary("\(resources.count) compose \(resources.count == 1 ? "resource" : "resources") updated", details: Array(resources.prefix(5)))
    }
    // MARK: - Table & Sanitization Helpers

    struct TableColumn { let name: String; let offset: Int }

    static func parseTableColumns(_ header: String) -> [TableColumn] {
        var cols: [TableColumn] = [], chars = Array(header), i = 0
        while i < chars.count {
            while i < chars.count && chars[i] == " " { i += 1 }
            guard i < chars.count else { break }
            let start = i; var name = ""
            while i < chars.count && !(chars[i] == " " && i + 1 < chars.count && chars[i + 1] == " ") { name.append(chars[i]); i += 1 }
            let t = name.trimmingCharacters(in: .whitespaces).uppercased()
            if !t.isEmpty { cols.append(TableColumn(name: t, offset: start)) }
        }
        return cols
    }

    static func splitMultiSpace(_ line: String) -> [String] {
        var parts: [String] = [], cur = "", chars = Array(line), i = 0
        while i < chars.count {
            if chars[i] == " " && i + 1 < chars.count && chars[i + 1] == " " {
                let t = cur.trimmingCharacters(in: .whitespaces); if !t.isEmpty { parts.append(t) }
                cur = ""; while i < chars.count && chars[i] == " " { i += 1 }
            } else { cur.append(chars[i]); i += 1 }
        }
        let t = cur.trimmingCharacters(in: .whitespaces); if !t.isEmpty { parts.append(t) }
        return parts
    }

    static func extractRowFields(_ row: String, _ cols: [TableColumn]) -> [String: String] {
        let cells = splitMultiSpace(row)
        var result: [String: String] = [:]
        if cells.count == cols.count { for (c, v) in zip(cols, cells) { result[c.name] = v }; return result }
        if cells.count == cols.count - 1, let pi = cols.firstIndex(where: { $0.name == "PORTS" }) {
            var ci = 0; for (idx, col) in cols.enumerated() where idx != pi && ci < cells.count { result[col.name] = cells[ci]; ci += 1 }
            return result
        }
        let chars = Array(row)
        for (idx, col) in cols.enumerated() where col.offset < chars.count {
            let end = idx + 1 < cols.count ? min(cols[idx + 1].offset, chars.count) : chars.count
            if col.offset < end {
                let val = String(chars[col.offset..<end]).trimmingCharacters(in: .whitespaces)
                if !val.isEmpty { result[col.name] = val }
            }
        }
        return result
    }

    static func defaultFailure(_ family: Family, _ action: String, _ exitCode: Int32?) -> String {
        (exitCode != nil && exitCode != 0) ? "\(family.rawValue) \(action) failed (exit \(exitCode ?? 0))" : "\(family.rawValue) \(action) failed"
    }

    static func cleanOutputLines(_ raw: String) -> [String] {
        guard !raw.isEmpty else { return [] }
        return stripANSI(raw).components(separatedBy: .newlines).map { l in
            l.lastIndex(of: "\r").map { String(l[l.index(after: $0)...]) } ?? l
        }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    static func stripANSI(_ input: String) -> String {
        var out = ""; out.reserveCapacity(input.count); var i = input.startIndex
        while i < input.endIndex {
            if input[i] == "\u{001B}" {
                let next = input.index(after: i)
                if next < input.endIndex && input[next] == "[" {
                    var j = input.index(after: next)
                    while j < input.endIndex { let c = input[j]; j = input.index(after: j); if c.isASCII && (c.isLetter || c == "~") { break } }
                    i = j; continue
                }
            }
            out.append(input[i]); i = input.index(after: i)
        }
        return out
    }

    static func sanitize(_ raw: String, limit: Int) -> String {
        let text = collapseSpaces(redactSecrets(redactURLCreds(stripANSI(raw))))
        return (text.count > limit && limit > 1) ? String(text.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…" : text
    }

    static func redactURLCreds(_ text: String) -> String {
        var result = text, offset = 0
        while offset < result.count {
            let start = result.index(result.startIndex, offsetBy: offset)
            guard let range = result.range(of: "://", range: start..<result.endIndex) else { break }
            let after = range.upperBound; var end = after
            while end < result.endIndex && !result[end].isWhitespace && result[end] != "'" && result[end] != "\"" { end = result.index(after: end) }
            let seg = result[after..<end]
            if let at = seg.firstIndex(of: "@"), at < (seg.firstIndex(of: "/") ?? end) {
                let nextOffset = result.distance(from: result.startIndex, to: after)
                result.replaceSubrange(after...at, with: ""); offset = nextOffset; continue
            }
            offset = result.distance(from: result.startIndex, to: end)
        }
        return result
    }

    static func redactSecrets(_ text: String) -> String {
        let prefixes = ["ghp_", "gho_", "ghu_", "ghs_", "github_pat_", "glpat-", "xoxb-", "xoxp-", "sk-", "AKIA", "AIza"]
        let keys = ["token", "secret", "password", "passwd", "api_key", "apikey", "private_key", "credential", "authorization"]
        var out: [String] = [], redactNext = false
        for word in text.split(separator: " ", omittingEmptySubsequences: false).map(String.init) {
            if redactNext { out.append("[redacted]"); redactNext = false; continue }
            let lower = word.lowercased()
            if lower == "bearer" || lower == "basic" { out.append(word); redactNext = true; continue }
            let stripped = word.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`,;()[]{}"))
            if prefixes.contains(where: { stripped.hasPrefix($0) && stripped.count >= $0.count + 8 }) { out.append("[redacted]"); continue }
            if let eq = word.firstIndex(of: "="), keys.contains(where: { word[..<eq].lowercased().contains($0) }) { out.append("\(word[...eq])[redacted]"); continue }
            out.append(word)
        }
        return out.joined(separator: " ")
    }

    static func collapseSpaces(_ text: String) -> String {
        var out = "", prev = false; out.reserveCapacity(text.count)
        for ch in text {
            if ch.isWhitespace || ch.isNewline { if !prev { out.append(" "); prev = true } }
            else if ch.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) { out.append(ch); prev = false }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    static func isHexHash(_ tok: String) -> Bool { (7...64).contains(tok.count) && tok.allSatisfy { $0.isASCII && $0.isHexDigit } }
    static func shortHash(_ tok: String) -> String { tok.count > 12 ? String(tok.prefix(7)) : tok }
    static func isStatSummary(_ line: String) -> Bool { line.contains("file changed") || line.contains("files changed") }
    static func extractDigest(_ line: String) -> String? {
        guard let r = line.range(of: "sha256:") else { return nil }
        let hex = line[r.upperBound...].prefix { $0.isHexDigit }; return hex.count >= 12 ? "sha256:\(hex.prefix(12))" : nil
    }
    static func extractHashRange(_ text: String) -> (old: String, new: String)? {
        for raw in text.split(separator: " ") {
            let tok = String(raw)
            for sep in ["...", ".."] {
                if let r = tok.range(of: sep) {
                    let l = String(tok[..<r.lowerBound]), right = String(tok[r.upperBound...])
                    if isHexHash(l) && isHexHash(right) { return (shortHash(l), shortHash(right)) }
                }
            }
        }
        return nil
    }
    static func extractWasHash(_ text: String) -> String? {
        guard let r = text.range(of: "(was ") else { return nil }
        let tok = String(text[r.upperBound...].prefix { $0.isASCII && $0.isHexDigit }); return isHexHash(tok) ? shortHash(tok) : nil
    }
    static func extractHashInParens(_ text: String) -> String? {
        guard let o = text.lastIndex(of: "("), let c = text.lastIndex(of: ")"), o < c else { return nil }
        let inside = String(text[text.index(after: o)..<c]).trimmingCharacters(in: .whitespaces); return isHexHash(inside) ? shortHash(inside) : nil
    }
    static func extractTrailingHex(_ text: String) -> String? {
        let cleaned = text.trimmingCharacters(in: CharacterSet(charactersIn: "()., "))
        guard let last = cleaned.split(separator: " ").last.map(String.init), isHexHash(last) else { return nil }; return shortHash(last)
    }
    static func extractQuotedAfter(_ text: String, _ prefix: String) -> String? {
        guard text.hasPrefix(prefix) else { return nil }
        let rest = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        guard rest.hasPrefix("'") else { return nil }
        let body = rest.dropFirst()
        guard let close = body.firstIndex(of: "'") else { return nil }
        let val = String(body[..<close]); return val.isEmpty ? nil : val
    }
    static func stripPrefix(_ text: String, _ prefixes: [String]) -> String {
        for p in prefixes where text.lowercased().hasPrefix(p.lowercased()) { return String(text.dropFirst(p.count)).trimmingCharacters(in: .whitespaces) }
        return text
    }
    static func stripComposeGlyphs(_ line: String) -> String {
        var rest = line.trimmingCharacters(in: .whitespaces)
        while let f = rest.first, "✔✓✘✗⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏⠿-".contains(f) { rest = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces) }
        return rest
    }
    static func stripTrailingTiming(_ line: String) -> String {
        let p = line.split(separator: " ")
        guard let last = p.last, last.hasSuffix("s"), last.count >= 2, last.dropLast().allSatisfy({ $0.isNumber || $0 == "." }) else { return line }
        return p.dropLast().joined(separator: " ")
    }
}
