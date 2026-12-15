import Foundation
import VeilProtocol
import VeilSystem

/// All work (including verification and execution windows) shares a single
/// policy-aware assertion. Loss of AC or disabling the policy bypasses grace.
actor HostPower {
    static let key = "host.sleep_policy"
    private let controller: KeepAwakeController
    private var busy = false
    private(set) var policy: VPSleepPolicy = .active

    init(controller: KeepAwakeController) {
        self.controller = controller
    }

    static func shouldPrevent(_ policy: VPSleepPolicy, busy: Bool, external: Bool?) -> Bool {
        busy && (policy == .active || (policy == .pluggedIn && external == true))
    }

    func configure(_ next: VPSleepPolicy) async {
        policy = next
        await update(busy)
    }

    func update(_ active: Bool) async {
        busy = active
        let external = policy == .pluggedIn ? MachinePower.sample().external : nil
        let permitted = Self.shouldPrevent(policy, busy: true, external: external)
        await controller.setActive(active && permitted, allowGrace: permitted)
    }

    func stop() async { await controller.stop() }

    func snapshot() async -> VPHostPower {
        let sample = MachinePower.sample()
        let holding = await controller.isHoldingAssertion
        return .with {
            $0.policy = policy
            $0.preventingIdleSleep = holding
            if let external = sample.external { $0.externalPower = external }
            if let charge = sample.percent { $0.batteryPercent = charge }
        }
    }
}
