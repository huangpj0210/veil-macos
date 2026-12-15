import Foundation
import IOKit.ps

/// HOST-05. Unknown battery data is distinct from 0%, and a desktop has no
/// internal battery. Ignore external UPS and connected accessory capacities.
public struct MachinePower: Sendable, Equatable {
    public var external: Bool?
    public var percent: UInt32?

    public static func sample() -> MachinePower {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return MachinePower() }
        let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        var result = MachinePower()
        if source == kIOPSACPowerValue { result.external = true }
        if source == kIOPSBatteryPowerValue { result.external = false }
        guard let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return result }
        for item in sources {
            guard let entry = IOPSGetPowerSourceDescription(info, item)?.takeUnretainedValue() as? [String: Any],
                  entry[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = entry[kIOPSCurrentCapacityKey] as? NSNumber,
                  let max = entry[kIOPSMaxCapacityKey] as? NSNumber, max.doubleValue > 0, current.doubleValue >= 0 else { continue }
            result.percent = UInt32(min(100, (current.doubleValue * 100 / max.doubleValue).rounded()))
            break
        }
        return result
    }
}
