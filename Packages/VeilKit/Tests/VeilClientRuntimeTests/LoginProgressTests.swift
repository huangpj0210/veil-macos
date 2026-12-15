import Foundation
import Testing
import VeilProtocol
import VeilClientRuntime

struct LoginProgressTests {
    @Test(arguments: ["openai-codex", "openai"])
    func targetedVerdictRequiresMatchingEvidence(target: String) {
        var provider = VPProviderInstance.with {
            $0.state = .ready
            $0.capabilities.accountLoginTargets = [target: "Fallback"]
        }
        #expect(provider.loginTargetName(target) == "Fallback")
        #expect(provider.loginTargetName("unknown") == "unknown")
        provider.capabilities.modelProviders = [.with { $0.id = target; $0.displayName = "OpenAI (ChatGPT Plus/Pro)" }]
        #expect(provider.loginTargetName(target) == "OpenAI (ChatGPT Plus/Pro)")
        var flow = VPSetupFlow.with { $0.phase = .succeeded; $0.loginTarget = target }
        #expect(LoginProgress(flow: flow, challenge: .init()) == .failed)
        flow.verifiedLoginTarget = target == "openai" ? "openai-codex" : "openai"
        #expect(LoginProgress(flow: flow, challenge: .init()) == .failed)
        flow.verifiedLoginTarget = target
        #expect(LoginProgress(flow: flow, challenge: .init()) == .verified)
        flow.phase = .failed
        #expect(LoginProgress(flow: flow, challenge: .init()) == .failed)
    }

    @Test func lifecycle() {
        var flow = VPSetupFlow.with { $0.phase = .running; $0.action = .login }
        let challenge = VPLoginChallenge.with { $0.kind = .browser }
        #expect(LoginProgress(flow: flow, challenge: challenge) == .preparing)
        flow.step = 1
        #expect(LoginProgress(flow: flow, challenge: challenge) == .browser)
        flow.phase = .verifying
        #expect(LoginProgress(flow: flow, challenge: challenge) == .verifying)
        flow.phase = .cancelled
        #expect(LoginProgress(flow: flow, challenge: challenge) == .cancelled)
        flow.phase = .failed
        #expect(LoginProgress(flow: flow, challenge: challenge) == .failed)
        flow.loginTimedOut = true
        #expect(LoginProgress(flow: flow, challenge: challenge) == .timedOut)
        flow.loginTimedOut = false
        flow.phase = .succeeded
        #expect(LoginProgress(flow: flow, challenge: challenge) == .verified)
    }

    @Test func hideStaleBackgroundFailuresWithoutMutatingCatalog() {
        var provider = VPProviderInstance.with { $0.state = .error; $0.error.code = "fixture" }
        let active = provider.presentingLogin(true)
        #expect(active.state == .loggingIn && !active.hasError)
        #expect(provider.presentingLogin(false).hasError)
        provider.state = .ready
        provider.capabilities.loginTargetKind = .modelProvider
        #expect(provider.presentingLogin(true).state == .ready)
    }

    @Test func callbacksAreNeverBrowserActions() {
        for url in ["http://localhost:3000/?code=fixture", "https://auth.openai.com/callback", "https://user@auth.openai.com/login",
                    "file:///tmp/test", "https://auth.openai.com/finish?code=fixture", "https://auth.openai.com/#access_token=fixture"] {
            #expect(LoginDestination.url(url, driver: "codex") == nil)
        }
        #expect(!LoginProgress.validResponse("x\ry"))
        #expect(LoginProgress.validResponse("http://localhost:1234/?code=fixture"))
    }
}
