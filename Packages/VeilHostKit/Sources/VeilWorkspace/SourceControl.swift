import Foundation
import VeilSystem

public struct PullRequestInfo: Sendable, Equatable {
    public var number: UInt32
    public var title: String
    public var url: String
    public var state: String
    public var checksState: String

    public init(number: UInt32, title: String, url: String, state: String, checksState: String = "") {
        self.number = number
        self.title = title
        self.url = url
        self.state = state
        self.checksState = checksState
    }
}

public struct GitStatusInfo: Sendable, Equatable {
    public var branch: String
    public var baseBranch: String
    public var ahead: UInt32
    public var behind: UInt32
    public var staged: UInt32
    public var unstaged: UInt32
    public var untracked: UInt32
    public var hasUpstream: Bool
    public var hasRemote: Bool
    public var hasGH: Bool
    public var pr: PullRequestInfo?

    public init(branch: String, baseBranch: String, ahead: UInt32, behind: UInt32,
                staged: UInt32, unstaged: UInt32, untracked: UInt32,
                hasUpstream: Bool, hasRemote: Bool, hasGH: Bool, pr: PullRequestInfo? = nil) {
        self.branch = branch
        self.baseBranch = baseBranch
        self.ahead = ahead
        self.behind = behind
        self.staged = staged
        self.unstaged = unstaged
        self.untracked = untracked
        self.hasUpstream = hasUpstream
        self.hasRemote = hasRemote
        self.hasGH = hasGH
        self.pr = pr
    }
}

public enum SourceControlError: Error, Sendable, Equatable {
    case emptyCommitMessage
    case nothingToCommit
    case noRemote
    case ghUnavailable
    case prFailed(String)
}

extension WorkspaceService {
    public func gitStatus(workspace: String, baseBranch: String? = nil, includePR: Bool = true,
                          environment: [String: String]) async throws -> GitStatusInfo {
        let output = try await git.run(["status", "--porcelain=v2", "--branch"], in: workspace, readOnly: true)
        var branch = ""
        var ahead: UInt32 = 0
        var behind: UInt32 = 0
        var staged: UInt32 = 0
        var unstaged: UInt32 = 0
        var untracked: UInt32 = 0
        var hasUpstream = false

        for line in output.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("# branch.head ") {
                let raw = String(line.dropFirst("# branch.head ".count))
                branch = raw == "(detached)" ? "HEAD" : raw
            } else if line.hasPrefix("# branch.upstream ") {
                hasUpstream = true
            } else if line.hasPrefix("# branch.ab ") {
                for part in line.dropFirst("# branch.ab ".count).split(separator: " ") {
                    if part.hasPrefix("+"), let value = UInt32(part.dropFirst()) { ahead = value }
                    if part.hasPrefix("-"), let value = UInt32(part.dropFirst()) { behind = value }
                }
            } else if line.hasPrefix("? ") {
                untracked += 1
            } else if line.hasPrefix("1 ") || line.hasPrefix("2 ") || line.hasPrefix("u ") {
                let cols = line.split(separator: " ", maxSplits: 2)
                if cols.count >= 2, cols[1].count >= 2 {
                    let xy = Array(cols[1])
                    if xy[0] != "." { staged += 1 }
                    if xy[1] != "." { unstaged += 1 }
                }
            }
        }

        let remotesRaw = await git.value(["remote"], in: workspace) ?? ""
        let hasRemote = !remotesRaw.split(whereSeparator: \.isNewline).isEmpty
        let resolvedBase: String = if let baseBranch {
            baseBranch
        } else {
            await inspect(workspace).defaultBranch ?? ""
        }
        let ghPath = Self.findGH(environment: environment)
        let pr: PullRequestInfo? = (includePR && hasRemote && ghPath != nil)
            ? await fetchCurrentPR(ghPath: ghPath!, workspace: workspace, environment: environment)
            : nil

        return GitStatusInfo(
            branch: branch,
            baseBranch: resolvedBase,
            ahead: ahead,
            behind: behind,
            staged: staged,
            unstaged: unstaged,
            untracked: untracked,
            hasUpstream: hasUpstream,
            hasRemote: hasRemote,
            hasGH: ghPath != nil,
            pr: pr
        )
    }

    public func gitCommit(workspace: String, message: String, stageAll: Bool, noVerify: Bool) async throws -> (sha: String, subject: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SourceControlError.emptyCommitMessage }
        if stageAll {
            try await git.run(["add", "-A"], in: workspace)
        }
        let staged = await git.value(["diff", "--cached", "--name-only"], in: workspace) ?? ""
        guard !staged.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SourceControlError.nothingToCommit
        }
        var args = ["commit", "-m", trimmed]
        if noVerify { args.append("--no-verify") }
        try await git.run(args, in: workspace)
        let sha = await git.value(["rev-parse", "HEAD"], in: workspace) ?? ""
        let subject = await git.value(["log", "-1", "--format=%s", "HEAD"], in: workspace) ?? trimmed
        return (sha, subject)
    }

    public func gitPush(workspace: String, setUpstream: Bool, noVerify: Bool) async throws -> (remote: String, branch: String) {
        let remotes = (await git.value(["remote"], in: workspace) ?? "")
            .split(whereSeparator: \.isNewline)
            .map(String.init)
        guard !remotes.isEmpty else { throw SourceControlError.noRemote }
        let remote = remotes.contains("origin") ? "origin" : remotes[0]
        guard !remote.hasPrefix("-") else { throw SourceControlError.noRemote }
        let branch = await currentBranch(workspace: workspace) ?? "HEAD"
        let hasUpstream = await git.value(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"], in: workspace) != nil
        var args = ["push"]
        if noVerify { args.append("--no-verify") }
        if setUpstream || !hasUpstream {
            args += ["-u", "--", remote, "HEAD"]
        }
        try await git.run(args, in: workspace)
        return (remote, branch)
    }

    public func gitCreatePR(workspace: String, title: String, body: String, base: String, draft: Bool,
                            noVerify: Bool, environment: [String: String]) async throws -> PullRequestInfo {
        guard let ghPath = Self.findGH(environment: environment) else { throw SourceControlError.ghUnavailable }
        let hasUpstream = await git.value(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"], in: workspace) != nil
        if !hasUpstream {
            _ = try await gitPush(workspace: workspace, setUpstream: true, noVerify: noVerify)
        }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { throw SourceControlError.prFailed("empty title") }
        var args = ["pr", "create", "--title", trimmedTitle, "--body", body]
        let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBase.isEmpty { args += ["--base", trimmedBase] }
        if draft { args.append("--draft") }
        let output = try await CommandRunner.run(ghPath, args, environment: environment, directory: workspace, timeout: .seconds(30))
        guard output.succeeded else {
            let detail = output.stderr.split(separator: "\n").last.map(String.init) ?? (output.timedOut ? "timeout" : "failed")
            throw SourceControlError.prFailed(detail)
        }
        if let fetched = await fetchCurrentPR(ghPath: ghPath, workspace: workspace, environment: environment) {
            return fetched
        }
        let url = output.trimmedStdout.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
        let number = url.split(separator: "/").last.flatMap { UInt32($0) } ?? 0
        return PullRequestInfo(number: number, title: trimmedTitle, url: url, state: draft ? "DRAFT" : "OPEN", checksState: "")
    }

    private static func findGH(environment: [String: String]) -> String? {
        ExecutableLocator.find("gh", path: environment["PATH"], extraDirectories: ["/opt/homebrew/bin", "/usr/local/bin"])
    }

    private func fetchCurrentPR(ghPath: String, workspace: String, environment: [String: String]) async -> PullRequestInfo? {
        guard let output = try? await CommandRunner.run(
            ghPath,
            ["pr", "view", "--json", "number,title,url,state,statusCheckRollup"],
            environment: environment,
            directory: workspace,
            timeout: .seconds(6)
        ), output.succeeded else { return nil }
        return Self.parsePRJSON(Data(output.stdout.utf8))
    }

    static func parsePRJSON(_ data: Data) -> PullRequestInfo? {
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let number = (raw["number"] as? NSNumber)?.uint32Value,
              let url = raw["url"] as? String else { return nil }
        let title = raw["title"] as? String ?? ""
        let state = raw["state"] as? String ?? "OPEN"
        let rollup = raw["statusCheckRollup"] as? [[String: Any]] ?? []
        let checksState = summarizeChecks(rollup)
        return PullRequestInfo(number: number, title: title, url: url, state: state, checksState: checksState)
    }

    private static func summarizeChecks(_ rollup: [[String: Any]]) -> String {
        guard !rollup.isEmpty else { return "" }
        var hasPending = false
        for item in rollup {
            let conclusion = (item["conclusion"] as? String ?? "").uppercased()
            let status = (item["status"] as? String ?? "").uppercased()
            let state = (item["state"] as? String ?? "").uppercased()
            if ["FAILURE", "ERROR", "CANCELLED", "TIMED_OUT", "ACTION_REQUIRED"].contains(conclusion)
                || ["FAILURE", "ERROR"].contains(state) {
                return "failure"
            }
            if (!status.isEmpty && status != "COMPLETED") || state == "PENDING" || state == "EXPECTED" {
                hasPending = true
            }
        }
        return hasPending ? "pending" : "success"
    }
}
