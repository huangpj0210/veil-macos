import Foundation
import Testing
import VeilEngine
import VeilProtocol
@testable import VeilProviders

@Suite("Provider failure classification")
struct FailureClassifierTests {
    private let instance = InstanceID("pin_acp")

    @Test func ratesAreRecognisedFromWording() {
        let limited = [
            "Rate limit exceeded. Please wait a moment before trying again.",
            "429 Too Many Requests",
            "You have hit your usage limit. Try again in 2h 5m.",
            "Quota exhausted.",
            "You exceeded your current quota, please check your plan and billing details.",
            "The model is overloaded. Please try again later.",
            "Your credit balance is too low to access the API.",
            "RESOURCE_EXHAUSTED: quota exceeded for model",
            "You have reached your monthly limit.",
            "Daily request limit exceeded",
        ]
        for message in limited {
            #expect(ProviderFailureClassifier.classify(message) == .rateLimited, "\(message)")
        }
    }

    @Test func unrelatedTextIsNotARateLimit() {
        let other = [
            "Invalid author metadata",
            "ENOENT: no such file or directory, open '/Users/me/quota-report/notes.md'",
            "Tool call failed: exit status 1",
            // Limits that are not the account's allowance.
            "Step limit reached",
            "Output token limit exceeded",
            "Recursion depth limit exceeded",
            "Concurrent subagent limit reached: 4 subagents are already running for this session.",
            "",
        ]
        for message in other {
            #expect(ProviderFailureClassifier.classify(message) == .unknown, "\(message)")
        }
    }

    /// A quota error that tells the user to check a key is still a quota error.
    @Test func earlierKindsWinOverLaterOnes() {
        #expect(ProviderFailureClassifier.classify("Quota exceeded. Check your plan and API key.") == .rateLimited)
        #expect(ProviderFailureClassifier.classify("Invalid API key") == .authentication)
        #expect(ProviderFailureClassifier.classify("InvalidModelError: rate limit tier unavailable") == .modelUnavailable)
        #expect(ProviderFailureClassifier.classify("This model's maximum context length is 200000 tokens") == .contextOverflow)
    }

    /// Without a resume the same words describe some other missing object.
    @Test func aMissingSessionOnlyCountsWhenAResumeWasAttempted() {
        let messages = ["Session not found: 0199-abc", "no rollout found for thread id 0199", "thread not found", "Invalid session id"]
        for message in messages {
            #expect(ProviderFailureClassifier.classify(message, attemptedResume: true) == .sessionNotFound, "\(message)")
            #expect(ProviderFailureClassifier.classify(message) != .sessionNotFound, "\(message)")
        }
        #expect(ProviderFailureClassifier.classify("Authentication required", attemptedResume: true) == .authentication)
    }

    /// The shapes the installed CLIs build: kimi 2.9.1 sends a generic message
    /// with `data.code`; devin 3000.17 sends `cognition.ai/errorKind`.
    @Test func declaredKindsInErrorDataWinOverTheMessage() {
        let kimi: JSONValue = ["code": "provider.rate_limit"]
        #expect(ProviderFailureClassifier.classify(message: "The turn failed.", data: kimi) == .rateLimited)
        #expect(ProviderFailureClassifier.classify(message: "The turn failed.", data: ["code": "provider.overloaded"]) == .rateLimited)
        #expect(ProviderFailureClassifier.classify(message: "The turn failed.", data: ["code": "context.overflow"]) == .contextOverflow)
        let devin: JSONValue = ["cognition.ai/errorKind": "resource_exhausted", "cognition.ai/retryable": true]
        #expect(ProviderFailureClassifier.classify(message: "Quota exhausted.", data: devin) == .rateLimited)
        #expect(ProviderFailureClassifier.classify(message: "Internal error", data: ["code": "provider.api_error"]) == .unknown)
        #expect(ProviderFailureClassifier.classify(message: "Internal error", data: nil) == .unknown)
    }

    @Test func detailsInErrorDataAreReadWhenTheMessageIsGeneric() {
        let data: JSONValue = ["details": "429 Too Many Requests: rate limit reached for requests"]
        #expect(ProviderFailureClassifier.classify(message: "Internal error", data: data) == .rateLimited)
        #expect(ProviderFailureClassifier.text(message: "Internal error", data: data)
            == "Internal error — 429 Too Many Requests: rate limit reached for requests")
        #expect(ProviderFailureClassifier.text(message: "Internal error", data: .string("boom")) == "Internal error — boom")
        #expect(ProviderFailureClassifier.text(message: "boom", data: .string("boom")) == "boom")
        #expect(ProviderFailureClassifier.text(message: "Internal error", data: ["retryable": true]) == "Internal error")
    }

    @Test func acpPromptFailuresBecomeLimitedTurns() {
        let kimi = JSONRPCConnection.RemoteError(code: -32603, message: "The turn failed.", data: ["code": "provider.rate_limit"])
        #expect(ACPMapping.promptOutcome(kimi, driver: "kimi", instance: instance) == .limited(resetAt: nil))

        let devin = JSONRPCConnection.RemoteError(code: -32011, message: "Quota exhausted.",
                                                  data: ["cognition.ai/errorKind": "resource_exhausted"])
        #expect(ACPMapping.promptOutcome(devin, driver: "devin", instance: instance) == .limited(resetAt: nil))

        let kiro = JSONRPCConnection.RemoteError(code: -32603, message: "Rate limit exceeded. Please wait a moment before trying again.")
        #expect(ACPMapping.promptOutcome(kiro, driver: "kiro", instance: instance) == .limited(resetAt: nil))

        let timed = JSONRPCConnection.RemoteError(code: -32603, message: "Usage limit reached. Try again in 1h 30m.")
        guard case let .limited(resetAt) = ACPMapping.promptOutcome(timed, driver: "grok", instance: instance), let resetAt else {
            Issue.record("expected a limited outcome with a reset time")
            return
        }
        #expect(abs(resetAt.timeIntervalSinceNow - 5400) < 5)
    }

    /// Pi and OpenCode report provider errors as text; both use the shared
    /// wording rules, so a quota mentioned in a path is not a limit.
    @Test func textOnlyAdaptersShareTheRateLimitRules() {
        #expect(PiMapping.outcome(errorMessage: "You exceeded your current quota", aborted: false, instance: instance, model: nil)
            == .limited(resetAt: nil))
        #expect(PiMapping.outcome(errorMessage: "The model is overloaded", aborted: false, instance: instance, model: nil)
            == .limited(resetAt: nil))
        let path = "ENOENT: no such file or directory, open '/work/quota-report.md'"
        #expect(PiMapping.outcome(errorMessage: path, aborted: false, instance: instance, model: nil)
            == .failed(DomainError(VPErrorCode.providerTurnFailed, ["driver": "pi", "reason": path])))

        let quota: JSONValue = ["name": "APIError", "data": ["message": "You exceeded your current quota", "statusCode": 400]]
        #expect(OpenCodeMapping.turnOutcome(error: quota, aborted: false, instance: instance, model: nil) == .limited(resetAt: nil))
        let status: JSONValue = ["name": "APIError", "data": ["message": "slow down", "statusCode": 429]]
        #expect(OpenCodeMapping.turnOutcome(error: status, aborted: false, instance: instance, model: nil) == .limited(resetAt: nil))
    }

    @Test func otherAcpFailuresKeepTheirMeaning() {
        let plain = JSONRPCConnection.RemoteError(code: -32603, message: "Invalid author metadata")
        guard case let .failed(error) = ACPMapping.promptOutcome(plain, driver: "grok", instance: instance) else {
            Issue.record("expected a failed outcome")
            return
        }
        #expect(error.code == VPErrorCode.providerTurnFailed)
        #expect(error.args["message"] == "Invalid author metadata")

        let withCause = JSONRPCConnection.RemoteError(code: -32603, message: "Internal error", data: ["details": "tool crashed"])
        #expect(ACPMapping.failure(withCause, driver: "kiro", instance: instance, isSessionSetup: false).args["message"]
            == "Internal error — tool crashed")

        let auth = JSONRPCConnection.RemoteError(code: -32000, message: "Authentication required")
        #expect(ACPMapping.failure(auth, driver: "grok", instance: instance).code == VPErrorCode.providerNotLoggedIn)
        // A quota error during session setup is not a login problem.
        let setupQuota = JSONRPCConnection.RemoteError(code: -32000, message: "Quota exhausted.")
        #expect(ACPMapping.failure(setupQuota, driver: "devin", instance: instance).code == VPErrorCode.providerRateLimited)
    }
}
