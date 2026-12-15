import Foundation
import os
import VeilEngine
import VeilProtocol

/// What a CLI wrote to stderr before it died, for the error that reports the
/// exit. The text reaches the event store and the client, so it is bounded and
/// stripped of anything that looks like a credential first (SEC-03).
enum ProcessDiagnostics {
    static let maxCharacters = 600
    private static let maxLines = 6

    /// The last few meaningful lines, redacted. Nil when there is nothing to say.
    static func summary(_ raw: Data) -> String? {
        guard !raw.isEmpty else { return nil }
        let text = String(decoding: raw, as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline)
            .map { stripControl(String($0)).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        let joined = redact(lines.suffix(maxLines).joined(separator: "\n"))
        guard joined.count > maxCharacters else { return joined }
        return "…" + joined.suffix(maxCharacters)
    }

    /// Adds the stderr summary to an exit error as `detail`.
    static func attach(_ tail: StderrTailBuffer?, to error: DomainError) -> DomainError {
        guard let detail = tail?.summary(), error.args["detail"] == nil else { return error }
        var error = error
        error.args["detail"] = detail
        return error
    }

    static func redact(_ text: String) -> String {
        var result = text
        for (pattern, template) in rules {
            result = pattern.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result), withTemplate: template)
        }
        return result
    }

    /// ANSI escape sequences and other control characters; tabs become spaces.
    private static func stripControl(_ line: String) -> String {
        let plain = ansi?.stringByReplacingMatches(in: line, range: NSRange(line.startIndex..., in: line), withTemplate: "") ?? line
        return String(String.UnicodeScalarView(plain.unicodeScalars.map { scalar in
            scalar == "\t" ? " " : scalar
        }.filter { $0.value >= 0x20 && $0.value != 0x7F }))
    }

    private static let ansi = try? NSRegularExpression(pattern: "\u{1B}(?:\\[[0-9;?]*[ -/]*[@-~]|\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)|[@-Z\\\\-_])")

    private static let rules: [(NSRegularExpression, String)] = {
        let patterns: [(String, String)] = [
            // Authorization headers and bearer tokens.
            (#"(?i)\b(authorization|proxy-authorization)\b(\s*[:=]\s*)\S+(?:\s+\S+)?"#, "$1$2[redacted]"),
            (#"(?i)\bbearer\s+[A-Za-z0-9._~+/=-]{8,}"#, "Bearer [redacted]"),
            // key=value and "key": "value" pairs whose name says it is a secret.
            (#"(?i)\b([A-Za-z0-9_.-]*(?:api[_-]?key|apikey|secret|token|password|passwd|credential|session[_-]?id|cookie)[A-Za-z0-9_.-]*)("?\s*[:=]\s*"?)[^\s"',;&]{4,}"#,
             "$1$2[redacted]"),
            // The same names as a command-line flag: `--api-key VALUE`.
            (#"(?i)(?<![A-Za-z0-9.-])(--?[A-Za-z0-9-]*(?:api-?key|secret|token|password|passwd|credential)[A-Za-z0-9-]*)(\s+)[^\s-][^\s]{3,}"#,
             "$1$2[redacted]"),
            // Well-known key shapes, wherever they appear.
            (#"\b(?:sk|pk|rk)[-_][A-Za-z0-9_-]{16,}"#, "[redacted]"),
            (#"\b(?:ghp|gho|ghu|ghs|ghr|github_pat)_[A-Za-z0-9_]{20,}"#, "[redacted]"),
            (#"\b(?:xai|glpat|gsk|hf|npm|pat|key|tok|whsec|xox[abpors])[-_][A-Za-z0-9_-]{16,}"#, "[redacted]"),
            (#"\bAIza[0-9A-Za-z_-]{30,}"#, "[redacted]"),
            (#"\bAKIA[0-9A-Z]{16}\b"#, "[redacted]"),
            (#"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#, "[redacted]"),
            // Credentials inside a URL.
            (#"(?i)\b([a-z][a-z0-9+.-]*://)[^/\s:@]+:[^/\s@]+@"#, "$1[redacted]@"),
            // An e-mail address names the account (PRV-10).
            (#"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, "[redacted]"),
            // So does the home directory.
            (#"/(?:Users|home)/[^/\s"':]+"#, "~"),
            // Anything long and opaque that survived, including a secret used
            // as a URL path segment: a hex run, or an unbroken run with no
            // word separators that mixes letters and digits. Function, package
            // and model names have separators or no digits, and stay readable.
            // `/` is left out of the run so a path or URL is judged one
            // segment at a time instead of being swallowed whole.
            (#"\b[A-Fa-f0-9]{32,}\b"#, "[redacted]"),
            (#"(?<![A-Za-z0-9+])(?=[A-Za-z0-9+]*[0-9])(?=[A-Za-z0-9+]*[A-Za-z])[A-Za-z0-9+]{24,}={0,2}(?![A-Za-z0-9+])"#,
             "[redacted]"),
            (#"(?<![A-Za-z0-9])[A-Z]{24,}(?![A-Za-z0-9])"#, "[redacted]"),
            // Base64 uses `/` too, so the rule above can leave the first part
            // of a split value behind. Take the neighbour that touches a
            // redaction when it looks like encoded data: mixed case inside one
            // segment, which path components and host names rarely have.
            (#"(?<![A-Za-z0-9+/])(?=[A-Za-z0-9+]*[a-z])(?=[A-Za-z0-9+]*[A-Z])[A-Za-z0-9+]{8,}/(?=\[redacted\])"#, ""),
            (#"(?<=\[redacted\])/(?=[A-Za-z0-9+]*[a-z])(?=[A-Za-z0-9+]*[A-Z])[A-Za-z0-9+]{8,}={0,2}(?![A-Za-z0-9+/])"#, ""),
        ]
        return patterns.compactMap { pattern, template in
            (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
        }
    }()
}

extension StderrTailBuffer {
    func summary() -> String? {
        ProcessDiagnostics.summary(snapshot())
    }
}
