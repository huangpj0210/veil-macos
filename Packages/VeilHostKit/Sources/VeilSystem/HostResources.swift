import Darwin
import Foundation
import IOKit.pwr_mgt

public enum HostPressureLevel: String, Codable, Sendable {
    case calm
    case elevated
    case high
}

public struct HostResourceSnapshot: Sendable, Equatable {
    public var activeCores: Int
    public var loadAverage1m: Double
    public var memoryFreeBytes: UInt64
    public var memoryTotalBytes: UInt64
    public var diskFreeBytes: UInt64
    public var thermalState: String
    public var pressure: HostPressureLevel

    public init(activeCores: Int, loadAverage1m: Double, memoryFreeBytes: UInt64, memoryTotalBytes: UInt64,
                diskFreeBytes: UInt64, thermalState: String, pressure: HostPressureLevel) {
        self.activeCores = activeCores
        self.loadAverage1m = loadAverage1m
        self.memoryFreeBytes = memoryFreeBytes
        self.memoryTotalBytes = memoryTotalBytes
        self.diskFreeBytes = diskFreeBytes
        self.thermalState = thermalState
        self.pressure = pressure
    }
}

public enum HostResourceSampler {
    public static func sample(diskPath: String = "/") -> HostResourceSnapshot {
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        var load = [Double](repeating: 0, count: 3)
        let loadAverage1m = getloadavg(&load, 1) > 0 ? load[0] : 0

        let totalMemory = ProcessInfo.processInfo.physicalMemory
        let freeMemory = readFreeMemoryBytes(totalMemory: totalMemory)

        let diskFree: UInt64
        if let values = try? URL(fileURLWithPath: diskPath).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage, capacity > 0 {
            diskFree = UInt64(capacity)
        } else {
            diskFree = 0
        }

        let thermalStateObj = ProcessInfo.processInfo.thermalState
        let thermalLabel: String = switch thermalStateObj {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "nominal"
        }

        let freeRatio = totalMemory > 0 ? Double(freeMemory) / Double(totalMemory) : 1.0
        let pressure: HostPressureLevel
        if thermalStateObj == .serious || thermalStateObj == .critical || loadAverage1m > Double(cores) * 1.25 || freeRatio < 0.10 {
            pressure = .high
        } else if loadAverage1m > Double(cores) * 0.80 || freeRatio < 0.20 {
            pressure = .elevated
        } else {
            pressure = .calm
        }

        return HostResourceSnapshot(activeCores: cores, loadAverage1m: loadAverage1m, memoryFreeBytes: freeMemory,
                                    memoryTotalBytes: totalMemory, diskFreeBytes: diskFree, thermalState: thermalLabel,
                                    pressure: pressure)
    }

    private static func readFreeMemoryBytes(totalMemory: UInt64) -> UInt64 {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let hostPort = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, hostPort) }
        let statsCount = Int(count)
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: statsCount) { intPtr in
                host_statistics64(hostPort, HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return totalMemory / 2 }
        var pageSize: vm_size_t = 0
        host_page_size(hostPort, &pageSize)
        let availablePages = UInt64(stats.free_count) + UInt64(stats.inactive_count) + UInt64(stats.purgeable_count)
        return min(totalMemory, availablePages * UInt64(pageSize))
    }
}

public protocol PowerAssertionBackend: Sendable {
    func acquire(reason: String) -> UInt32?
    func release(_ id: UInt32)
}

public struct IOKitPowerAssertionBackend: PowerAssertionBackend {
    public init() {}

    public func acquire(reason: String) -> UInt32? {
        var assertionID: IOPMAssertionID = 0
        let status = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &assertionID
        )
        return status == kIOReturnSuccess ? assertionID : nil
    }

    public func release(_ id: UInt32) {
        IOPMAssertionRelease(id)
    }
}

/// Prevents idle system sleep while agents or background execution windows are
/// active, holding for a short grace period across back-to-back runs (HOST-05).
public actor KeepAwakeController {
    private let backend: any PowerAssertionBackend
    private let grace: Duration
    private let reason: String
    private var assertionID: UInt32?
    private var releaseTask: Task<Void, Never>?
    private var active = false
    private var stopped = false

    public init(backend: any PowerAssertionBackend = IOKitPowerAssertionBackend(),
                grace: Duration = .seconds(60),
                reason: String = "Veil agents are working") {
        self.backend = backend
        self.grace = grace
        self.reason = reason
    }

    public var isHoldingAssertion: Bool { assertionID != nil }

    public func setActive(_ active: Bool, allowGrace: Bool = true) {
        guard !stopped else { return }
        self.active = active
        if active {
            releaseTask?.cancel()
            releaseTask = nil
            if assertionID == nil {
                assertionID = backend.acquire(reason: reason)
            }
        } else if !allowGrace {
            releaseTask?.cancel()
            releaseNow()
        } else if assertionID != nil, releaseTask == nil {
            releaseTask = Task { [weak self, grace] in
                try? await Task.sleep(for: grace)
                guard !Task.isCancelled else { return }
                await self?.releaseNow()
            }
        }
    }

    private func releaseNow() {
        releaseTask = nil
        guard !active else { return }
        if let id = assertionID {
            assertionID = nil
            backend.release(id)
        }
    }

    public func stop() {
        stopped = true
        releaseTask?.cancel()
        releaseTask = nil
        if let id = assertionID {
            assertionID = nil
            backend.release(id)
        }
    }
}
