import Foundation
import Testing
import VeilEngine
import VeilProviders
import VeilToolchain
@testable import VeilHostServices

@Suite("Driver Abstraction Invariants")
struct DriverAbstractionInvariantTests {
    @Test func builtInDriversMatchManifestAndIsolationProfiles() async {
        let drivers = DriverRegistry.builtInDrivers()
        let manifest = ProviderManifest.builtIn

        #expect(drivers.count == manifest.count)
        #expect(Set(drivers.map(\.kind)) == Set(manifest.map(\.driver)))
        #expect(Set(AgentIsolation.profiles.keys) == Set(drivers.map(\.kind)))

        for driver in drivers {
            let entry = ProviderManifest.entry(for: driver.kind)
            #expect(entry != nil)
            guard let entry else { continue }

            let descriptor = driver.descriptor
            #expect(!descriptor.isSynthetic)
            #expect(!descriptor.isPlaceholder)
            #expect(descriptor.executable == entry.executable)
            #expect(descriptor.defaultDirectories == entry.defaultDirectories)
            #expect(descriptor.minimumVersion?.description == entry.minimumVersion)
            #expect(descriptor.versionArguments == entry.versionArguments)
            #expect(descriptor.isolation != nil)
            #expect(AgentIsolation.profiles[driver.kind] == descriptor.isolation)

            let missingContext = ProbeContext(instanceID: InstanceID("invariant-\(driver.kind)"),
                                              environment: ["PATH": "/nonexistent"],
                                              executablePath: "/nonexistent/veil-missing-\(driver.kind)")
            let probed = await driver.probe(missingContext)
            #expect(!probed.capabilities.isSynthetic)
            #expect(!probed.capabilities.permissionModes.isEmpty)
            for mode in probed.capabilities.permissionModes {
                #expect(probed.capabilities.modeSupport[mode] != nil)
            }
            for target in probed.capabilities.accountLoginTargets.keys {
                #expect(entry.loginVariants?[target] != nil)
            }

            let placeholder = ManifestOnlyDriver(entry)
            #expect(!placeholder.descriptor.isSynthetic)
            #expect(placeholder.descriptor.isPlaceholder)
            #expect(placeholder.descriptor.versionArguments == entry.versionArguments)
            #expect(placeholder.descriptor.isolation == nil)
        }
    }

    @Test func syntheticReplayDriverDeclaresExpectedDescriptor() {
        let synthetic = ReplayDriver()
        #expect(synthetic.descriptor.isSynthetic)
        #expect(!synthetic.descriptor.isPlaceholder)
        #expect(synthetic.descriptor.receivesBuiltinMCP)
        #expect(synthetic.descriptor.isolation == nil)

        let nonsynthetic = ReplayDriver(isSynthetic: false)
        #expect(!nonsynthetic.descriptor.isSynthetic)
    }
}
