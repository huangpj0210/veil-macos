import Foundation

/// WS-01: a thread running on the shared main checkout must not switch
/// branches — every thread on that checkout would suddenly work on something
/// else. Enforcement is layered:
///
/// 1. Commands that funnel through the approval flow are declined outright
///    here, with feedback telling the agent what to do instead.
/// 2. Sessions opened on a shared checkout carry `instructions` (where the
///    agent has a native instructions channel), so the rule is not a surprise.
/// 3. The post-turn checkpoint reads the branch back; a drift the first two
///    layers missed becomes a visible notice in the timeline.
///
/// Detection is static and conservative: an ambiguous `git checkout` target
/// counts as a switch, because only the repository knows whether it names a
/// branch or a path. File restoration with `--` never counts.
public enum BranchGuard {
    /// Model-facing guidance for sessions on a shared checkout (§7.2 hosts
    /// instructions in English, like handoffs).
    public static let instructions = """
        This workspace is the user's shared main checkout, not a private branch. \
        Never switch, create, or delete branches here: no git checkout or git switch to another branch, \
        no git branch -d. Stay on the current branch. To discard file changes use git restore instead.
        """

    /// What a declined branch switch tells the agent.
    public static let declineFeedback = """
        Switching branches is not allowed in this workspace: it is a shared checkout, \
        and other threads depend on the current branch. Stay on the current branch. \
        To discard file changes use `git restore` (or `git checkout -- <path>`); \
        to inspect history use read-only commands like git log and git show.
        """

    /// True when the command line would move HEAD onto another branch or
    /// detach it. Anything the lexer cannot parse is not proof of a switch —
    /// it is already high risk and reaches a person.
    public static func switchesBranch(command: String) -> Bool {
        guard let segments = ShellLexer.segments(command) else { return false }
        return segments.contains { switchesBranch(words: $0.words) }
    }

    static func switchesBranch(words: [String]) -> Bool {
        var remaining = words
        while let first = remaining.first, ["(", ")", "{", "}"].contains(first) || (!first.hasPrefix("-") && first.contains("=")) {
            remaining.removeFirst()
        }
        guard let first = remaining.first else { return false }
        let tool = (first as NSString).lastPathComponent
        let arguments = Array(remaining.dropFirst())
        // `zsh -lc '…'` or `bash -e -c '…'` → judge the inner command line.
        if ["sh", "bash", "zsh"].contains(tool) {
            var idx = 0
            while idx < arguments.count {
                let flag = arguments[idx]
                if flag == "-c" || (flag.hasPrefix("-") && !flag.hasPrefix("--") && flag.dropFirst().contains("c")) {
                    if idx + 1 < arguments.count {
                        return switchesBranch(command: arguments[idx + 1])
                    }
                    return false
                }
                if flag.hasPrefix("-") {
                    idx += 1
                    continue
                }
                break
            }
        }
        if tool == "env" || tool == "command" {
            let inner = Array(arguments.drop { $0.contains("=") || $0.hasPrefix("-") })
            guard !inner.isEmpty, inner != arguments else { return false }
            return switchesBranch(words: inner)
        }
        guard tool == "git", let (subcommand, rest) = gitSubcommand(arguments) else { return false }
        switch subcommand {
        case "switch":
            // Switching branches is the entire purpose of the subcommand.
            return true
        case "checkout":
            return checkoutSwitches(rest)
        default:
            return false
        }
    }

    /// The subcommand after git's global options, and its own arguments.
    /// `-C`, `-c`, `--git-dir`, `--work-tree` and `--namespace` take values.
    static func gitSubcommand(_ arguments: [String]) -> (sub: String, rest: [String])? {
        var index = 0
        while index < arguments.count {
            let word = arguments[index]
            if ["-C", "-c", "--git-dir", "--work-tree", "--namespace"].contains(word) {
                index += 2
                continue
            }
            if word.hasPrefix("-") {
                index += 1
                continue
            }
            return (word, Array(arguments[(index + 1)...]))
        }
        return nil
    }

    static func checkoutSwitches(_ arguments: [String]) -> Bool {
        for word in arguments {
            // Create-or-move flags in any spelling: separate, combined short, long.
            if ["-b", "-B", "-c", "-C", "-d", "--detach", "--orphan"].contains(word) { return true }
            if word.hasPrefix("-"), !word.hasPrefix("--"), word.dropFirst().contains(where: { "bBcCd".contains($0) }) { return true }
        }
        if arguments.contains("--") {
            // `git checkout <tree-ish> -- <paths>` restores files; it does not switch.
            return false
        }
        // No `--` disambiguation: any target (including `-` for `@{-1}`) is
        // ambiguous between branch and path, and git prefers the branch.
        return arguments.contains { $0 == "-" || !$0.hasPrefix("-") }
    }
}
