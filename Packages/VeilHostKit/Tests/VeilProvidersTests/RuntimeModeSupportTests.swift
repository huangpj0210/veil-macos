import Foundation
import Testing
import VeilEngine
@testable import VeilProviders

@Suite struct RuntimeModeSupportTests {
    @Test func namedModeProvidersDeclareNativeIDs() {
        #expect(ClaudeDriver.capabilities.modeSupport[.supervised]?.nativeID == "manual")
        #expect(ClaudeDriver.capabilities.modeSupport[.autoAcceptEdits]?.nativeID == "acceptEdits")
        #expect(ClaudeDriver.capabilities.modeSupport[.auto]?.nativeID == "auto")
        #expect(ClaudeDriver.capabilities.modeSupport[.fullAccess]?.nativeID == "bypassPermissions")

        #expect(ZCodeDriver.capabilities.modeSupport[.supervised]?.nativeID == "build")
        #expect(ZCodeDriver.capabilities.modeSupport[.autoAcceptEdits]?.nativeID == "edit")
        #expect(ZCodeDriver.capabilities.modeSupport[.auto]?.nativeID == "guarded")
        #expect(ZCodeDriver.capabilities.modeSupport[.fullAccess]?.nativeID == "yolo")
    }

    @Test func acpProfilesDeclareSessionModeRealizations() {
        #expect(ACPProfile.antigravity.capabilities.modeSupport[.supervised]?.nativeID == "default")
        #expect(ACPProfile.antigravity.capabilities.modeSupport[.autoAcceptEdits]?.nativeID == "accept-edits")
        #expect(ACPProfile.antigravity.capabilities.modeSupport[.auto]?.nativeID == "auto")
        #expect(ACPProfile.antigravity.capabilities.permissionModes == [.supervised, .autoAcceptEdits, .auto, .fullAccess])
        #expect(ACPProfile.antigravity.capabilities.modeSupport[.fullAccess]?.nativeID == nil)
        #expect(ACPProfile.kimi.capabilities.modeSupport[.fullAccess]?.nativeID == "yolo")

        // Kiro and Grok full access is the adapter answering ACP permission
        // requests itself; there is no named provider mode to display.
        #expect(ACPProfile.kiro.capabilities.modeSupport[.fullAccess]?.nativeID == nil)
        #expect(ACPProfile.grok.capabilities.modeSupport[.fullAccess]?.nativeID == nil)
    }

    @Test func unsupportedModesHaveAnExplicitSupervisedFallback() {
        for capabilities in [CodexDriver.capabilities, ACPProfile.kiro.capabilities, ACPProfile.antigravity.capabilities] {
            for mode in RuntimeMode.allCases where !capabilities.permissionModes.contains(mode) {
                #expect(capabilities.support(for: mode).fallback == .supervised)
                #expect(capabilities.effectiveMode(mode) == .supervised)
            }
        }
    }

    @Test func piDeclaresFullAccessAndExplicitFallbacks() {
        let capabilities = PiDriver.capabilities
        #expect(capabilities.permissionModes == [.fullAccess])
        #expect(capabilities.modeSupport[.fullAccess]?.nativeID == nil)
        for mode in [RuntimeMode.supervised, .autoAcceptEdits, .auto] {
            #expect(capabilities.support(for: mode).fallback == .fullAccess)
            #expect(capabilities.effectiveMode(mode) == .fullAccess)
        }
    }

    @Test func openCodeDeclaresModesAndAutoFallbackToSupervised() {
        let capabilities = OpenCodeDriver.capabilities
        #expect(capabilities.permissionModes == [.supervised, .autoAcceptEdits, .fullAccess])
        #expect(capabilities.modeSupport[.supervised]?.nativeID == nil)
        #expect(capabilities.modeSupport[.autoAcceptEdits]?.nativeID == nil)
        #expect(capabilities.modeSupport[.fullAccess]?.nativeID == nil)
        #expect(capabilities.support(for: .auto).fallback == .supervised)
        #expect(capabilities.effectiveMode(.auto) == .supervised)
    }

    @Test func devinDeclaresModesAndSupervisedFallback() {
        let capabilities = ACPProfile.devin.capabilities
        #expect(capabilities.permissionModes == [.autoAcceptEdits, .auto, .fullAccess])
        #expect(capabilities.modeSupport[.autoAcceptEdits]?.nativeID == "accept-edits")
        #expect(capabilities.modeSupport[.auto]?.nativeID == "smart")
        #expect(capabilities.modeSupport[.fullAccess]?.nativeID == "bypass")
        #expect(capabilities.support(for: .supervised).fallback == .autoAcceptEdits)
        #expect(capabilities.effectiveMode(.supervised) == .autoAcceptEdits)
    }
}
