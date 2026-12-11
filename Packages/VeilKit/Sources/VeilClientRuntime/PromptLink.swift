import Foundation
import VeilProtocol

/// Parsed `veil://` deep link for opening a thread or pre-filling a new-thread
/// draft without ever auto-executing.
public enum PromptLink: Equatable, Sendable {
    case openThread(threadID: String)
    case newThread(project: String?, prompt: String?, driver: String?, model: String?, mode: VPRuntimeMode?, worktree: Bool?)

    public static func parse(_ url: URL) -> PromptLink? {
        guard url.scheme?.lowercased() == "veil",
              let host = url.host?.lowercased(), !host.isEmpty else {
            return nil
        }
        switch host {
        case "thread":
            let id = url.pathComponents.dropFirst().first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !id.isEmpty else { return nil }
            return .openThread(threadID: id)
        case "new":
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func param(_ name: String) -> String? {
                guard let value = items.first(where: { $0.name == name })?.value?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
                return value
            }
            let mode: VPRuntimeMode? = switch param("mode")?.lowercased() {
            case "supervised": .supervised
            case "auto_edits", "autoacceptedits", "auto_accept_edits": .autoAcceptEdits
            case "auto": .auto
            case "full_access", "fullaccess": .fullAccess
            default: nil
            }
            let worktree: Bool? = switch param("worktree")?.lowercased() {
            case "1", "true", "yes": true
            case "0", "false", "no": false
            default: nil
            }
            return .newThread(
                project: param("project"),
                prompt: items.first(where: { $0.name == "prompt" })?.value,
                driver: param("driver"),
                model: param("model"),
                mode: mode,
                worktree: worktree
            )
        default:
            return nil
        }
    }
}
