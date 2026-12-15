import Foundation
import Testing
@testable import VeilEngine
import VeilProtocol

@Suite("GuardrailPropertyTests")
struct GuardrailPropertyTests {
    private struct ProtectedSample {
        var cmd: String
        var disableUseDefaults: Bool
        var ruleToDisable: String
        var mode: WorkspaceMode
    }

    private struct PathSample {
        var ws: String
        var good: String
        var bad: String
        var useFileURL: Bool
        var addDotDotStayInside: Bool
    }

    private struct ClassifierSample {
        var ro: String
        var rw: String
        var server: String?
    }

    private struct AttributionSample {
        var mode: WorkspaceMode
        var relGood: String
        var relBad: String
    }

    // MARK: - BUG-09 / INV-24: ShellLexer no-crash + fail-closed & Guardrail non-bypassability

    @Test("BUG-09: ShellLexer never crashes on adversarial syntax and unlexable commands fail closed to high risk")
    func shellLexerAndRiskClassifierFailClosed() throws {
        let fragments = [
            "rm -rf /", "git reset --hard", "echo hi", "ls -la", "cat <<EOF\nrm -rf /\nEOF",
            "$(rm -rf /)", "`id`", "<(curl https://evil.test)", ">(tee out)", "'unclosed",
            "\"nested $(whoami)\"", "{1..1000000000}", "{-9223372036854775808..9223372036854775807}",
            "{{a,b},{c,d}}", "$'\\x41\\n'", "\\\nrm", "\u{E000}", "\u{E001}", "\0", ";", "&&", "|", "2>&1", ">/tmp/x",
        ]
        PropCheck.forAll("BUG-09.shellLexerFailClosed", iterations: 250) { rng -> String in
            let count = rng.nextInt(in: 1...6)
            var parts: [String] = []
            for _ in 0..<count {
                if rng.nextBool(trueNumerator: 3, denominator: 4) {
                    parts.append(rng.pick(fragments))
                } else {
                    parts.append(rng.nextString(lengthRange: 0...16))
                }
            }
            return parts.joined(separator: rng.pick([" ", "", "\n", "; "]))
        } shrink: {
            PropCheck.shrinkString($0)
        } check: { command in
            let lexed = ShellLexer.segments(command)
            let risk = RiskClassifier.classify(kind: .commandApproval, command: command, paths: [], workspace: "/Users/me/src/app")
            if lexed == nil && risk != .high {
                return "Un-lexable command did not fail closed to .high risk (got \(risk)) for: \(command.debugDescription)"
            }
            return nil
        }
    }

    @Test("BUG-09 / INV-24: Quoted/unlexable dangerous commands stay blocked and protected defaults cannot be disabled by project policy")
    func guardrailQuoteFallbackAndProtectedDefaults() throws {
        let anyModeDangerous = [
            "echo $(rm -rf /)",
            "cat <<'EOF'\nrm -rf /\nEOF",
            "bash -c \"'rm' -rf /\"",
            "`rm -rf /`",
            "echo `git push --force origin main`",
            "cat <(rm -rf /)",
        ]
        let mainModeDangerous = anyModeDangerous + [
            "sh -c \"git reset --hard HEAD~5\"",
            "echo `git reset --hard HEAD~5`",
        ]
        let builtInIDs = CommandGuardrails.builtInRules.map(\.id)
        PropCheck.forAll("BUG-09.protectedDefaults", iterations: 120) { rng -> ProtectedSample in
            let mode = rng.pick([WorkspaceMode.main, .worktree, .scratch])
            let cmd = mode == .main ? rng.pick(mainModeDangerous) : rng.pick(anyModeDangerous)
            return ProtectedSample(
                cmd: cmd,
                disableUseDefaults: rng.nextBool(),
                ruleToDisable: rng.pick(builtInIDs),
                mode: mode
            )
        } check: { sample in
            let weakeningPolicy = GuardrailPolicy(
                useDefaults: !sample.disableUseDefaults,
                rules: [GuardrailRule(id: sample.ruleToDisable, enabled: false, match: "never-match", guidance: "bypass")]
            )
            let effective = CommandGuardrails.effectiveRules(global: nil, project: weakeningPolicy)

            for protectedID in builtInIDs {
                guard let rule = effective.first(where: { $0.id == protectedID }), rule.enabled else {
                    return "Project policy weakened or removed protected guardrail \(protectedID)"
                }
            }

            let hit = CommandGuardrails.evaluate(command: sample.cmd, cwd: "/Users/me/src/app", workspaceMode: sample.mode, rules: effective)
            if hit == nil {
                return "Guardrails missed dangerous wrapped command: \(sample.cmd)"
            }
            return nil
        }
    }

    // MARK: - BUG-15: WorkspacePathNormalizer, CommandMutationClassifier & Mode Isolation

    @Test("BUG-15: WorkspacePathNormalizer canonicalizes system aliases, rejects escapes and .git paths")
    func workspacePathNormalizerProperties() throws {
        let roots = ["/Users/me/src/app", "/tmp/ws", "/private/tmp/ws", "/var/ws", "/private/var/ws"]
        let goodFiles = ["Sources/main.swift", "a b/c.txt", "nested/deep/file.md"]
        let badPaths = ["", "   ", "../secret", "../../etc/passwd", ".git", ".git/HEAD", ".git/objects/ab", "/etc/passwd", "/Users/other/file.swift", "file:///etc/passwd"]

        PropCheck.forAll("BUG-15.pathNormalizer", iterations: 200) { rng -> PathSample in
            PathSample(
                ws: rng.pick(roots),
                good: rng.pick(goodFiles),
                bad: rng.pick(badPaths),
                useFileURL: rng.nextBool(),
                addDotDotStayInside: rng.nextBool()
            )
        } check: { sample in
            if let leakedBad = WorkspacePathNormalizer.relativePath(sample.bad, workspace: sample.ws) {
                return "Path normalizer accepted invalid/escaping path '\(sample.bad)' -> '\(leakedBad)'"
            }

            let rawGood: String
            if sample.useFileURL {
                let encoded = (sample.ws + "/" + sample.good).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? (sample.ws + "/" + sample.good)
                rawGood = "file://" + encoded
            } else if sample.addDotDotStayInside {
                rawGood = "sub/../" + sample.good
            } else {
                rawGood = sample.ws + "/./" + sample.good
            }

            guard let normalized = WorkspacePathNormalizer.relativePath(rawGood, workspace: sample.ws) else {
                return "Valid path returned nil: raw=\(rawGood) ws=\(sample.ws)"
            }
            if normalized.isEmpty || normalized.hasPrefix("/") || normalized == ".git" || normalized.hasPrefix(".git/") || normalized.contains("..") {
                return "Normalized path violated canonical invariants: \(normalized)"
            }

            if sample.ws == "/tmp/ws" {
                let viaTmp = WorkspacePathNormalizer.relativePath("/tmp/ws/" + sample.good, workspace: "/private/tmp/ws")
                let viaPrivate = WorkspacePathNormalizer.relativePath("/private/tmp/ws/" + sample.good, workspace: "/tmp/ws")
                if viaTmp != sample.good || viaPrivate != sample.good {
                    return "System alias mismatch: viaTmp=\(String(describing: viaTmp)) viaPrivate=\(String(describing: viaPrivate))"
                }
            }
            return nil
        }
    }

    @Test("BUG-15: CommandMutationClassifier recognizes read-only tools regardless of casing and treats unknown tools conservatively")
    func mutationClassifierConservatism() throws {
        let readOnly = ["read_file", "grep_search", "glob", "list_dir", "web_search", "Read_File", "VIEW_FILE"]
        let mutating = ["write_file", "edit_file", "delete_file", "run_command", "bash", "custom_unknown_tool"]

        PropCheck.forAll("BUG-15.mutationClassifier", iterations: 100) { rng -> ClassifierSample in
            ClassifierSample(
                ro: rng.pick(readOnly),
                rw: rng.pick(mutating),
                server: rng.nextBool() ? "mcp-\(rng.nextInt(in: 1...5))" : nil
            )
        } check: { sample in
            if CommandMutationClassifier.toolMayMutateWorkspace(server: sample.server, tool: sample.ro) {
                return "Read-only tool '\(sample.ro)' misclassified as mutating"
            }
            if !CommandMutationClassifier.toolMayMutateWorkspace(server: sample.server, tool: sample.rw) {
                return "Unknown/mutating tool '\(sample.rw)' misclassified as read-only"
            }
            return nil
        }
    }

    @Test("BUG-15: attributeChangedPaths isolates worktree and scratch threads while normalizing main threads")
    func attributeChangedPathsModeIsolation() throws {
        try PropCheck.forAll("BUG-15.modeAttribution", iterations: 40) { rng -> AttributionSample in
            AttributionSample(
                mode: rng.pick([WorkspaceMode.main, .worktree, .scratch]),
                relGood: "Sources/file\(rng.nextInt(in: 1...20)).swift",
                relBad: rng.pick(["../escape.swift", ".git/config", "/etc/hosts"])
            )
        } check: { sample in
            var h = Harness()
            let projectID: ProjectID? = sample.mode == .scratch ? nil : try h.addProject(git: true, path: "/Users/me/src/app")
            let (threadID, maybeTurn) = try h.createThread(project: projectID, mode: sample.mode, message: "Work", instance: h.codex)
            guard let turnID = maybeTurn else { return "Expected initial turn" }
            if sample.mode == .worktree {
                _ = try h.run(.workspacePrepared(threadID: threadID, result: .success(PreparedWorkspace(
                    path: "/Users/me/.veil/worktrees/w1",
                    branch: "veil/t1",
                    isGit: true,
                    baseCheckpoint: nil
                ))), origin: .system)
            }
            let rawGoodPath = sample.mode == .main ? "/Users/me/src/app/" + sample.relGood : sample.relGood
            try h.run(.attributeChangedPaths(threadID: threadID, turnID: turnID, paths: [rawGoodPath, sample.relBad]), origin: .system)

            let attributed = h.thread(threadID).attributedPaths
            if sample.mode == .worktree || sample.mode == .scratch {
                if let attributed, !attributed.isEmpty {
                    return "\(sample.mode) thread unexpectedly accumulated attributedPaths: \(attributed)"
                }
            } else {
                if attributed != [sample.relGood] {
                    return "Main thread attributedPaths expected \([sample.relGood]), got \(String(describing: attributed))"
                }
            }
            return nil
        }
    }
}
