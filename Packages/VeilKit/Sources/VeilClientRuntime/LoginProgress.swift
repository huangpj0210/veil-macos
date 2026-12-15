import Foundation
import VeilProtocol

/// Only a terminal host verdict can succeed. The CLI's words and the
/// background provider snapshot are never evidence of a completed login.
public enum LoginProgress: Equatable, Sendable {
    case preparing, browser, choice, secret, submitted, confirm, enter, verifying
    case verified, failed, cancelled, timedOut, cancelling, disconnected, startFailed

    public init(flow: VPSetupFlow, challenge: VPLoginChallenge) {
        if flow.loginTimedOut { self = .timedOut; return }
        switch flow.phase {
        case .succeeded:
            self = flow.loginTarget == flow.verifiedLoginTarget ? .verified : .failed
        case .failed: self = .failed
        case .cancelled: self = .cancelled
        case .verifying: self = .verifying
        case .running where flow.step > 0:
            switch challenge.kind {
            case .submitted: self = .submitted
            case .choice where flow.showsTerminalInput: self = .choice
            case .confirm where flow.showsTerminalInput: self = .confirm
            case .enter where flow.showsTerminalInput: self = .enter
            case .secret where flow.showsTerminalInput: self = .secret
            case .browser: self = .browser
            default: self = .preparing
            }
        default: self = .preparing
        }
    }

    public var active: Bool {
        switch self {
        case .verified, .failed, .cancelled, .timedOut, .startFailed: false
        default: true
        }
    }

    public static func validResponse(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count < 8192
            && !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

extension VPProviderInstance {
    public func loginTargetName(_ target: String) -> String {
        let option = capabilities.modelProviders.first { $0.id == target }?.displayName
        for value in [option, capabilities.accountLoginTargets[target]] {
            if let name = value?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        }
        return target
    }

    public func presentingLogin(_ active: Bool) -> Self {
        guard active, !(capabilities.loginTargetKind == .modelProvider && isReady) else { return self }
        var copy = self
        copy.state = .loggingIn
        copy.clearError()
        return copy
    }
}
