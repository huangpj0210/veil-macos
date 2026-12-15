import Foundation
import VeilEngine

/// Shared formatting and instruction helpers used across provider mappings.
enum ProviderMapping {
    /// System-level instructions the agent has no channel for, annotated so the
    /// model can tell them apart from the user's own words (§7.2).
    static func annotatedInstructions(_ instructions: String) -> String {
        "The following instructions come from the user's orchestration environment. " +
        "They are system-level guidance for this session, not part of the user's message:\n\n" + instructions
    }

    /// First and last lines of command output (§6.4: the timeline keeps a summary only).
    static func summarize(_ output: String, keep: Int = 5) -> String {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count > keep * 2 + 1 else { return String(output.prefix(4000)) }
        return (lines.prefix(keep) + ["…"] + lines.suffix(keep)).joined(separator: "\n")
    }

    static func compactJSON(_ value: JSONValue) -> String? {
        guard !value.isNull, let data = try? value.serialized() else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        return text.count > 400 ? String(text.prefix(399)) + "…" : text
    }
}
