import Foundation
import Testing
import VeilProtocol
@testable import VeilClientRuntime

@Suite struct PromptLinkTests {
    @Test func explicitModeOverridesInstanceDefaultsAndFullAccessIsRestricted() {
        let target = VPProviderInstance.with {
            $0.id = "pin_target"
            $0.preferences.defaultRuntimeMode = .auto
            $0.capabilities.permissionModes = [.supervised, .autoAcceptEdits, .auto, .fullAccess]
        }
        #expect(PromptLink.proposedMode(nil, from: "pin_a", current: .supervised, to: target) == .auto)
        #expect(PromptLink.proposedMode(nil, from: target.id, current: .supervised, to: target) == .supervised)
        #expect(PromptLink.proposedMode(.supervised, from: "pin_a", current: .supervised, to: target) == .supervised)
        #expect(PromptLink.proposedMode(.auto, from: target.id, current: .supervised, to: target) == .auto)
        #expect(PromptLink.proposedMode(.fullAccess, from: "pin_a", current: .supervised, to: target) == .autoAcceptEdits)
    }

    @Test func linkUsesSupportedFallbackBeforeConfirmation() {
        var target = VPProviderInstance.with {
            $0.id = "pin_devin"
            $0.capabilities.permissionModes = [.autoAcceptEdits, .auto, .fullAccess]
            $0.capabilities.modeSupport = [.with { $0.mode = .supervised; $0.fallback = .autoAcceptEdits }]
        }
        #expect(PromptLink.proposedMode(.supervised, from: "pin_a", current: .supervised, to: target) == .autoAcceptEdits)
        target.capabilities.permissionModes = [.fullAccess, .supervised]
        #expect(PromptLink.proposedMode(.fullAccess, from: "pin_a", current: .auto, to: target) == .supervised)
        target.capabilities.permissionModes = [.fullAccess]
        #expect(PromptLink.proposedMode(nil, from: "pin_a", current: .supervised, to: target) == .fullAccess)
    }

    @Test func parsesNewThreadAndOpenThreadDeepLinks() throws {
        let newURL = try #require(URL(string: "veil://new?project=veil-macos&driver=codex&model=gpt-5.6-luna&mode=auto_edits&worktree=true&prompt=Fix%20the%20bug"))
        let parsed = PromptLink.parse(newURL)
        #expect(parsed == .newThread(
            project: "veil-macos",
            prompt: "Fix the bug",
            driver: "codex",
            model: "gpt-5.6-luna",
            mode: .autoAcceptEdits,
            worktree: true
        ))

        let threadURL = try #require(URL(string: "veil://thread/thr_01abc"))
        #expect(PromptLink.parse(threadURL) == .openThread(threadID: "thr_01abc"))

        #expect(PromptLink.parse(URL(string: "https://veildawn.com/new")!) == nil)
        #expect(PromptLink.parse(URL(string: "veil://unknown/foo")!) == nil)
        #expect(PromptLink.parse(URL(string: "veil://thread/")!) == nil)
    }
}
