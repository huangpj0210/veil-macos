import AppIntents
import AppKit
import Foundation
import VeilClientRuntime

/// App Intent to open a specific Veil thread (MAC-09).
struct OpenVeilThreadIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.open_thread.title"
    static let openAppWhenRun = true

    @Parameter(title: "intent.open_thread.param")
    var threadID: String

    @MainActor
    func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .veilOpenThread, object: threadID)
        NSApp.activate(ignoringOtherApps: true)
        return .result()
    }
}

/// App Intent to start a new thread inside a specific project (MAC-09).
struct OpenVeilProjectIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.open_project.title"
    static let openAppWhenRun = true

    @Parameter(title: "intent.open_project.param")
    var projectID: String

    @MainActor
    func perform() async throws -> some IntentResult {
        let trimmed = projectID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let link = PromptLink.newThread(
                project: trimmed,
                prompt: nil,
                driver: nil,
                model: nil,
                mode: nil,
                worktree: nil
            )
            NotificationCenter.default.post(name: .veilOpenPromptLink, object: link)
        } else {
            NotificationCenter.default.post(name: .veilNewThread, object: nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        return .result()
    }
}

/// App Intent to open a new thread composer in Veil (MAC-09).
struct StartVeilThreadIntent: AppIntent {
    static let title: LocalizedStringResource = "intent.new_thread.title"
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .veilNewThread, object: nil)
        NSApp.activate(ignoringOtherApps: true)
        return .result()
    }
}

struct VeilAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartVeilThreadIntent(),
            phrases: ["Start a new thread in \(.applicationName)"],
            shortTitle: "intent.new_thread.short",
            systemImageName: "square.and.pencil"
        )
    }
}
