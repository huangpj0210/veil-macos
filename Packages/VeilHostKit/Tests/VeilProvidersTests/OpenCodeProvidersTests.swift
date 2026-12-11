import Foundation
import Testing
import VeilEngine
import VeilSystem
import VeilToolchain
@testable import VeilProviders

@Suite struct OpenCodeProvidersTests {
    @Test func definitionsAreConsistentWithManifestAndCapabilities() throws {
        let options = OpenCodeProviders.options
        let ids = options.map(\.id)
        #expect(!ids.isEmpty)
        #expect(Set(ids).count == ids.count)

        let entry = try #require(ProviderManifest.entry(for: "opencode"))
        #expect(entry.executable == "opencode")
        #expect(entry.loginCommand == nil)
        #expect(entry.npmPackage == "opencode-ai")
        #expect(entry.homebrewUpdateCommand == "brew upgrade opencode")
        let variants = try #require(entry.loginVariants)

        let subscriptionIDs = Set(options.filter(\.accountLogin).map(\.id))
        #expect(subscriptionIDs == Set(variants.keys))
        for id in subscriptionIDs {
            #expect(variants[id] == "opencode auth login -p \(id)")
        }

        let envRegex = /^[A-Z][A-Z0-9_]*$/
        for option in options {
            if let envVar = option.apiKeyEnvVar {
                #expect(envVar.wholeMatch(of: envRegex) != nil)
            }
        }

        let caps = OpenCodeDriver.capabilities
        #expect(caps.loginTargetKind == .modelProvider)
        #expect(caps.modelProviders == options)
        #expect(caps.accountLoginTargets == OpenCodeProviders.accountLoginTargets)
        #expect(caps.steer)
        #expect(caps.resume)
        #expect(caps.rollback)
        #expect(caps.compaction)
        #expect(caps.nativeSubagents)
        #expect(caps.declineFeedbackInApproval)
        #expect(caps.accountUsage)
        #expect(caps.mcp == .http)

        let descriptor = OpenCodeDriver.descriptor
        #expect(!descriptor.supportsPassiveLoginCheck)
        #expect(descriptor.additiveLogin)
        #expect(descriptor.receivesBuiltinMCP)
        #expect(descriptor.supportsCatalogHarvest)
        #expect(descriptor.harvestsSlashCommands)
        #expect(descriptor.apiKeySupport == .modelProviders(
            environmentVariables: OpenCodeProviders.environmentVariables,
            logoutArguments: OpenCodeProviders.logoutArguments
        ))
    }
}
