import Foundation

public struct GuardrailRule: Codable, Sendable, Equatable {
    public var id: String
    public var enabled: Bool
    public var match: String
    public var unless: String?
    public var cwd: String?
    public var workspaceModes: [WorkspaceMode]?
    public var guidance: String

    public init(id: String, enabled: Bool = true, match: String, unless: String? = nil, cwd: String? = nil,
                workspaceModes: [WorkspaceMode]? = nil, guidance: String) {
        self.id = id
        self.enabled = enabled
        self.match = match
        self.unless = unless
        self.cwd = cwd
        self.workspaceModes = workspaceModes
        self.guidance = guidance
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        match = try container.decode(String.self, forKey: .match)
        unless = try container.decodeIfPresent(String.self, forKey: .unless)
        cwd = try container.decodeIfPresent(String.self, forKey: .cwd)
        workspaceModes = try container.decodeIfPresent([WorkspaceMode].self, forKey: .workspaceModes)
        guidance = try container.decode(String.self, forKey: .guidance)
    }
}

public struct GuardrailPolicy: Codable, Sendable, Equatable {
    public var useDefaults: Bool
    public var rules: [GuardrailRule]

    public init(useDefaults: Bool = true, rules: [GuardrailRule] = []) {
        self.useDefaults = useDefaults
        self.rules = rules
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        useDefaults = try container.decodeIfPresent(Bool.self, forKey: .useDefaults) ?? true
        rules = try container.decodeIfPresent([GuardrailRule].self, forKey: .rules) ?? []
    }
}

public struct GuardrailHit: Sendable, Equatable {
    public var ruleID: String
    public var guidance: String

    public init(ruleID: String, guidance: String) {
        self.ruleID = ruleID
        self.guidance = guidance
    }
}

/// Pure, declarative command guardrails evaluated before an agent command
/// runs (APR-04). Unlike `RiskClassifier` (which raises remote approval auth),
/// a guardrail immediately rejects predictable footguns with corrective
/// guidance so the agent can self-correct without interrupting the user.
public enum CommandGuardrails {
    public static let builtInRules: [GuardrailRule] = [
        GuardrailRule(
            id: "protect-root-delete",
            match: #"(?m)(?:^|[;&|({`]\s*|\s)(?:(?:/\S*/)?rm)\s+(?:-(?:[a-zA-Z]+|-recursive|-force)\s+)*-(?:[a-zA-Z]*[rR][a-zA-Z]*|-recursive)(?:\s+(?:-(?:[a-zA-Z]+|-recursive|-force)|--))*(?:\s+(?!-)[^;&|\s]+)*\s+(?:"?(?:/+|~/?|\$HOME/?|\$\{HOME\}/?)(?:\*)?"?|"?[^\s;&|`$]*(?:\$\{|\$[A-Za-z_]|`|\$\()[^\s;&|]*"?)(?:\s|$|[;&|)}`])"#,
            guidance: "Recursive deletion of /, ~, or a variable/substitution operand is blocked. Spell out the exact subdirectory inside the workspace literally."
        ),
        GuardrailRule(
            id: "protect-force-push",
            match: #"(?m)(?:^|[;&|({`]\s*|\s)(?:(?:/\S*/)?git)\b[^;&|\n`]*\bpush\b[^;&|\n`]*(?:\s-(?:[a-zA-Z]*f[a-zA-Z]*)|\s--force(?:=\S+)?|\s\+\S+)(?:(?=\s|$|[;&|)}`]))"#,
            unless: #"--force-with-lease|--force-if-includes"#,
            guidance: "Plain force push is blocked to avoid overwriting remote history. Use `git push --force-with-lease` after checking remote status."
        ),
        GuardrailRule(
            id: "protect-main-destructive-git",
            match: #"(?m)(?:^|[;&|({`]\s*|\s)(?:(?:/\S*/)?git)\b[^;&|\n`]*\b(?:reset\s+[^;&|\n`]*--hard|clean\s+[^;&|\n`]*-(?:[a-zA-Z]*f[a-zA-Z]*|-force))"#,
            workspaceModes: [.main],
            guidance: "Destructive git reset --hard / git clean -f is blocked on the shared main checkout because other threads share it. Use `git restore <path>` for specific files or switch to a worktree thread."
        ),
    ]

    public static func effectiveRules(global: GuardrailPolicy?, project: GuardrailPolicy?) -> [GuardrailRule] {
        var merged: [GuardrailRule] = (global?.useDefaults == false) ? [] : builtInRules
        func mergeGlobal(_ rules: [GuardrailRule]) {
            for rule in rules {
                if let index = merged.firstIndex(where: { $0.id == rule.id }) {
                    merged[index] = rule
                } else {
                    merged.append(rule)
                }
            }
        }
        if let global { mergeGlobal(global.rules) }
        // Project policies come from checked-in repos: they may add stricter rules
        // with new IDs, never disable built-in or global guardrails.
        if let project {
            let protectedIDs = Set(merged.map(\.id))
            for rule in project.rules where rule.enabled && !protectedIDs.contains(rule.id) {
                merged.append(rule)
            }
        }
        return merged.filter(\.enabled)
    }

    public static func validate(_ policy: GuardrailPolicy) -> [String] {
        var invalid: [String] = []
        for rule in policy.rules {
            let id = rule.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let guidance = rule.guidance.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, !guidance.isEmpty else {
                invalid.append(rule.id)
                continue
            }
            if (try? NSRegularExpression(pattern: rule.match)) == nil {
                invalid.append(rule.id)
                continue
            }
            if let unless = rule.unless, (try? NSRegularExpression(pattern: unless)) == nil {
                invalid.append(rule.id)
                continue
            }
            if let cwd = rule.cwd, (try? NSRegularExpression(pattern: cwd)) == nil {
                invalid.append(rule.id)
                continue
            }
        }
        return invalid
    }

    public static func evaluate(command: String, cwd: String?, workspaceMode: WorkspaceMode, rules: [GuardrailRule]) -> GuardrailHit? {
        let candidates = candidateCommands(command)
        for rule in rules where rule.enabled {
            if let modes = rule.workspaceModes, !modes.contains(workspaceMode) {
                continue
            }
            if let cwdPattern = rule.cwd {
                guard let cwd, matches(cwdPattern, in: cwd) else { continue }
            }
            guard let matchRegex = try? NSRegularExpression(pattern: rule.match) else { continue }
            for candidate in candidates {
                let subcommands = candidateSubcommands(candidate)
                for sub in subcommands {
                    let range = NSRange(sub.startIndex..<sub.endIndex, in: sub)
                    guard matchRegex.firstMatch(in: sub, range: range) != nil else { continue }
                    if let unless = rule.unless, matches(unless, in: sub) {
                        continue
                    }
                    return GuardrailHit(ruleID: rule.id, guidance: rule.guidance)
                }
            }
        }
        return nil
    }

    private static func candidateSubcommands(_ command: String) -> [String] {
        guard let segments = ShellLexer.segments(command), !segments.isEmpty else {
            // The lexer refuses what it cannot reason about (substitution,
            // here-documents, unbalanced quotes), yet the shell may still run
            // such commands with quoted operands intact — `rm -rf '/' &&
            // echo $(date)` is valid zsh. Evaluate a quote/escape-normalized
            // copy alongside the raw text so quoting cannot hide operands.
            // Normalization only ever joins tokens, so it cannot conceal a
            // match; over-matching fails safe toward approval.
            let normalized = quoteNormalized(command)
            return normalized == command ? [command] : [command, normalized]
        }
        return segments.map { segment in
            segment.words
                .map { word in
                    word.contains(" ") || word.contains("\t") ? "\"\(word)\"" : word
                }
                .joined(separator: " ")
        }.filter { !$0.isEmpty }
    }

    /// Strips shell quoting and escapes the way the shell itself would see
    /// the words: single quotes literal, double quotes with backslash escapes,
    /// backslash escaping the next character outside quotes. Purely lexical —
    /// unbalanced input degrades to best effort, which is fine for a fallback.
    static func quoteNormalized(_ command: String) -> String {
        var result = ""
        result.reserveCapacity(command.count)
        var quote: Character?
        var escaped = false
        for character in command {
            if escaped {
                result.append(character)
                escaped = false
                continue
            }
            switch quote {
            case "'":
                if character == "'" { quote = nil } else { result.append(character) }
            case "\"":
                if character == "\"" { quote = nil }
                else if character == "\\" { escaped = true }
                else { result.append(character) }
            default:
                if character == "'" || character == "\"" { quote = character }
                else if character == "\\" { escaped = true }
                else { result.append(character) }
            }
        }
        if escaped { result.append("\\") }
        return result
    }

    public static func truncatedCommand(_ command: String, maxLength: Int = 120) -> String {
        let collapsed = command.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(max(1, maxLength - 1))) + "…"
    }

    private static func matches(_ pattern: String, in text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, range: range) != nil
    }

    private static func candidateCommands(_ command: String) -> [String] {
        var result: [String] = [command]
        var seen: Set<String> = [command]
        var queue: [String] = [command]
        while let current = queue.first {
            queue.removeFirst()
            guard let segments = ShellLexer.segments(current) else { continue }
            for segment in segments {
                for inner in unwrappedShellCommands(words: segment.words) where seen.insert(inner).inserted {
                    result.append(inner)
                    queue.append(inner)
                }
            }
        }
        return result
    }

    private static func unwrappedShellCommands(words: [String]) -> [String] {
        var remaining = words
        while let first = remaining.first, ["(", ")", "{", "}"].contains(first) || (!first.hasPrefix("-") && first.contains("=")) {
            remaining.removeFirst()
        }
        guard let first = remaining.first else { return [] }
        let tool = (first as NSString).lastPathComponent
        let arguments = Array(remaining.dropFirst())
        if tool == "env" || tool == "command" {
            let inner = Array(arguments.drop { $0.contains("=") || $0.hasPrefix("-") })
            guard !inner.isEmpty, inner != arguments else { return [] }
            return unwrappedShellCommands(words: inner)
        }
        if ["sh", "bash", "zsh"].contains(tool) {
            var idx = 0
            while idx < arguments.count {
                let flag = arguments[idx]
                if flag == "-c" || (flag.hasPrefix("-") && !flag.hasPrefix("--") && flag.dropFirst().contains("c")) {
                    return idx + 1 < arguments.count ? [arguments[idx + 1]] : []
                }
                if flag.hasPrefix("-") {
                    idx += 1
                    continue
                }
                break
            }
        }
        return []
    }
}
