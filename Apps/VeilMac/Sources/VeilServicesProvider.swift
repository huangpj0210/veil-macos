import AppKit
import Foundation
import VeilClientRuntime

/// Handles macOS Services menu ("Send to Veil") payloads by pre-filling a new-thread draft
/// without auto-sending (MAC-06, SEC-06).
@MainActor
final class VeilServicesProvider: NSObject {
    static let shared = VeilServicesProvider()

    @objc func sendToVeil(
        _ pboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        let text = pboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let urls = (pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []

        var parts: [String] = []
        if let text, !text.isEmpty {
            parts.append(text)
        }
        for url in urls {
            parts.append(url.path)
        }

        guard !parts.isEmpty else {
            error.pointee = "No text or file path provided" as NSString
            return
        }

        let combined = parts.joined(separator: "\n")
        NSApp.activate(ignoringOtherApps: true)
        NotificationCenter.default.post(
            name: .veilOpenPromptLink,
            object: PromptLink.newThread(
                project: nil,
                prompt: combined,
                driver: nil,
                model: nil,
                mode: nil,
                worktree: nil
            )
        )
    }
}
