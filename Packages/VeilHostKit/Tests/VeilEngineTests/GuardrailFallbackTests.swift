import Testing
@testable import VeilEngine

/// Regression: commands combining lexer-unanalyzable constructs (substitution,
/// here-documents, process substitution) with quoted dangerous operands must
/// still hit guardrails — the shell executes them with quotes stripped even
/// though ShellLexer cannot model them.
@Test func lexerFailureCannotHideQuotedOperands() {
    let rules = CommandGuardrails.builtInRules
    for cmd in [
        "rm -rf '/' && echo $(date)",
        "rm -rf '/' && echo `date`",
        "echo $(date) && rm -rf '/'",
        "rm -rf '/' <<EOF\nx\nEOF",
        "rm -rf '/' && cat <(echo x)",
        "rm -rf ~ '/' && echo $(true)",
        "rm -rf '/' \"$(echo x)\"",
    ] {
        let hit = CommandGuardrails.evaluate(command: cmd, cwd: "/tmp", workspaceMode: .worktree, rules: rules)
        #expect(hit?.ruleID == "protect-root-delete", Comment(rawValue: cmd))
    }
}

@Test func quoteNormalizationStripsLikeTheShell() {
    #expect(CommandGuardrails.quoteNormalized("rm -rf '/'") == "rm -rf /")
    #expect(CommandGuardrails.quoteNormalized("rm -rf ''/") == "rm -rf /")
    #expect(CommandGuardrails.quoteNormalized("rm -rf /'/'") == "rm -rf //")
    #expect(CommandGuardrails.quoteNormalized("r\\m -rf /") == "rm -rf /")
    #expect(CommandGuardrails.quoteNormalized("echo 'a b'") == "echo a b")
    #expect(CommandGuardrails.quoteNormalized("echo \"a\\\"b\"") == "echo a\"b")
    // Unbalanced input degrades to best effort without crashing.
    _ = CommandGuardrails.quoteNormalized("echo 'unterminated")
    _ = CommandGuardrails.quoteNormalized("trailing\\")
}

/// Benign commands without dangerous payloads stay unblocked through the
/// fallback path (substitution alone is not a crime).
@Test func lexerFailureFallbackKeepsBenignCommandsClear() {
    let rules = CommandGuardrails.builtInRules
    for cmd in [
        "echo today-is-$(date +%F)",
        "cat <<EOF\nhello world\nEOF",
        "ls $(pwd)/src",
    ] {
        #expect(CommandGuardrails.evaluate(command: cmd, cwd: "/tmp", workspaceMode: .worktree, rules: rules) == nil, Comment(rawValue: cmd))
    }
}

@Test func braceExpansionFailsClosedEvenOnTheLastWord() {
    for term in ["{1..65}", "{1..2048}", "{1..2..0}", "{1..2..\(Int.min)}",
                 "{\(Int.min)..\(Int.max)}", "{1..9999999999999999999999999}", String(repeating: "{", count: 512)] {
        for line in ["echo x" + term, "echo x" + term + " end", "echo ok > x" + term] {
            #expect(ShellLexer.segments(line) == nil)
            #expect(RiskClassifier.classify(command: line, workspace: "/tmp") == .high)
        }
    }
    #expect(ShellLexer.segments("echo {\(Int.max - 1)..\(Int.max)}")?.first?.words == ["echo", String(Int.max - 1), String(Int.max)])
    #expect(ShellLexer.segments("echo {\(Int.min + 1)..\(Int.min)}")?.first?.words == ["echo", String(Int.min + 1), String(Int.min)])
    #expect(ShellLexer.segments("echo {a..f..2} {03..01}")?.first?.words == ["echo", "a", "c", "e", "03", "02", "01"])
}
