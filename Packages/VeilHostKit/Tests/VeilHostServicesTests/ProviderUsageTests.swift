import Foundation
import Testing
import VeilClientRuntime
import VeilEngine
import VeilProtocol
import VeilProviders
@testable import VeilHostServices

private actor UsageDriver: ProviderDriver {
    let kind = "usage-test"
    private(set) var calls: [ProbeContext] = []
    private(set) var probes = 0

    func probe(_ context: ProbeContext) async -> ProbeResult {
        probes += 1
        var capabilities = Capabilities()
        capabilities.accountUsage = true
        return ProbeResult(state: .ready, executablePath: "/test/agent", capabilities: capabilities, models: [.init(id: "before")])
    }

    func accountUsage(_ context: ProbeContext) async throws -> AccountInfo? {
        calls.append(context)
        if calls.count > 1 { throw NSError(domain: "private upstream detail", code: -32001) }
        return AccountInfo(
            kind: "test",
            plan: "team",
            usage: [
                .init(usedPercent: 31, windowMinutes: 300, resetsAt: Date(timeIntervalSince1970: 1_800_000_000), scope: "Fast",
                      usedAmount: "31", limitAmount: "100", remainingAmount: "69", details: [.init(label: "tool", value: "3")]),
                .init(usedPercent: 86.25, kind: .monthly, isBonus: true),
            ],
            credits: .init(amount: "0", unlimited: false, hasCredits: false),
            accountName: "hedy@veildawn.host",
            accountNameKind: .email,
            workspaceName: "近水楼台",
            resetCredits: .init(availableCount: 2, items: [.init(title: "Full reset", expiresAt: Date(timeIntervalSince1970: 1_800_100_000))]),
            layout: .cadenceArcs,
            accent: .emerald
        )
    }

    func openSession(_ request: SessionRequest) async throws -> any ProviderSession {
        Issue.record("A usage read must not open an agent session")
        throw ProviderFailure(VPErrorCode.providerUnsupported)
    }
}

@Suite struct ProviderUsageTests {
    @Test func queryUsesOnlyTheNamedIsolatedInstanceAndLeavesTheCatalogAlone() async throws {
        let fixture = Fixture(), driver = UsageDriver()
        let host = try await fixture.start(others: [driver])
        defer { Task { await host.shutdown() } }
        let client = try await fixture.client()
        defer { client.close() }
        let list: VPProviderListResponse = try await client.call(.providerList)
        let instance = try #require(list.providers.first { $0.driver == driver.kind })
        #expect(instance.capabilities.accountUsage)
        #expect(!instance.capabilities.usageReporting)
        #expect(await driver.calls.isEmpty)
        let request = VPProviderUsageRequest.with { $0.instanceID = instance.id }
        let reply: VPProviderUsageResponse = try await client.call(.providerUsage, request)
        #expect(reply.checkedAtMs > 0)
        #expect(reply.account.hasCredits && reply.account.credits.amount == "0")
        #expect(reply.account.plan == "team")
        #expect(reply.account.accountName == "hedy@veildawn.host")
        #expect(reply.account.accountNameKind == .email)
        #expect(reply.account.workspaceName == "近水楼台")
        #expect(reply.account.layout == .cadenceArcs)
        #expect(reply.account.accent == .emerald)
        #expect(reply.account.resetCredits.availableCount == 2)
        #expect(reply.account.resetCredits.items.first?.title == "Full reset")
        #expect(reply.account.usage.first?.scope == "Fast")
        #expect(reply.account.usage.first?.remainingAmount == "69")
        #expect(reply.account.usage.first?.details.first?.label == "tool")
        #expect(reply.account.usage.first?.resetsAtMs == 1_800_000_000_000)
        #expect(reply.account.usage.last?.kind == .monthly)
        #expect(reply.account.usage.last?.isBonus == true)
        #expect(reply.account.usage.first?.hasPreciseUsedPercent == false)
        #expect(reply.account.usage.last?.usedPercent == 86)
        #expect(reply.account.usage.last?.preciseUsedPercent == 86.25)
        let calls = await driver.calls
        #expect(calls.count == 1)
        #expect(calls.first?.environment["VEIL_AGENT_INSTANCE"] == instance.id)
        #expect(calls.first?.environment["HOME"]?.hasSuffix("/agents/\(instance.id)/home") == true)
        #expect(calls.first?.executablePath == "/test/agent")
        do {
            let _: VPProviderUsageResponse = try await client.call(.providerUsage, request)
            Issue.record("Expected a sanitized query error")
        } catch let error as VPRemoteError {
            #expect(error.error.code == "provider.probe_failed")
            #expect(error.error.args == ["driver": driver.kind, "step": "usage"])
        }
        let after: VPProviderListResponse = try await client.call(.providerList)
        #expect(after.providers.first { $0.id == instance.id } == instance)
        #expect(await driver.probes == 1)
        let replay = try #require(list.providers.first { $0.driver == "replay" })
        for id in ["", replay.id, InstanceID.make().rawValue] {
            await #expect(throws: VPRemoteError.self) {
                let _: VPProviderUsageResponse = try await client.call(.providerUsage, VPProviderUsageRequest.with { $0.instanceID = id })
            }
        }
        #expect(await driver.calls.count == 2)
    }
}
