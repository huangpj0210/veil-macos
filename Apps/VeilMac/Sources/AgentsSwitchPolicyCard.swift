import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Per-instance failover policy (MA-26), idle compaction mode (THR-16),
/// and native long-running goal capability indicator (THR-12).
struct AgentsSwitchPolicyCard: View {
    @Environment(HostStore.self) private var host
    let provider: VPProviderInstance

    private var crossProviderCandidates: [VPProviderInstance] {
        host.shell.providers.values
            .filter { $0.driver != provider.driver && !$0.isSynthetic && $0.state != .unsupported }
            .sorted { ($0.driver, $0.displayName, $0.id) < ($1.driver, $1.displayName, $1.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("agents.failover.title")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(VeilTheme.primaryText)

            HStack {
                Text("agents.failover.fallback")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                Spacer(minLength: 12)
                Picker("agents.failover.fallback", selection: fallbackBinding) {
                    Text("agents.failover.none").tag("")
                    ForEach(crossProviderCandidates, id: \.id) { candidate in
                        Text(verbatim: candidateLabel(candidate)).tag(candidate.id)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 240)
            }

            if !provider.preferences.fallbackInstanceID.isEmpty {
                Toggle("agents.failover.on_limit", isOn: autoSwitchOnLimitBinding)
                    .font(.system(size: 12))

                HStack {
                    Text("agents.failover.after_failures")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                    Spacer(minLength: 12)
                    Picker("agents.failover.after_failures", selection: failuresThresholdBinding) {
                        Text("agents.failover.off").tag(UInt32(0))
                        Text("agents.failover.failures_1").tag(UInt32(1))
                        Text("agents.failover.failures_2").tag(UInt32(2))
                        Text("agents.failover.failures_3").tag(UInt32(3))
                        Text("agents.failover.failures_5").tag(UInt32(5))
                    }
                    .labelsHidden()
                    .frame(maxWidth: 160)
                }
            }

            if provider.capabilities.compaction {
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("agents.idle_compaction.title")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                        if !provider.capabilities.reportsCacheExpiry {
                            Text("agents.idle_compaction.no_cache_expiry")
                                .font(.system(size: 11))
                                .foregroundStyle(VeilTheme.tertiaryText)
                        }
                    }
                    Spacer(minLength: 12)
                    Picker("agents.idle_compaction.title", selection: idleCompactionBinding) {
                        Text("agents.idle_compaction.ask").tag("ask")
                        if provider.capabilities.reportsCacheExpiry {
                            Text("agents.idle_compaction.auto").tag("auto")
                        }
                        Text("agents.idle_compaction.never").tag("never")
                    }
                    .labelsHidden()
                    .frame(maxWidth: 160)
                }
            }

            if provider.capabilities.longRunningGoal {
                Divider()
                Label("agents.capability.long_running_goal", systemImage: "flag.checkered")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
        }
        .padding(14)
        .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private func candidateLabel(_ candidate: VPProviderInstance) -> String {
        let base = VeilLabels.driver(candidate.driver)
        return candidate.displayName.isEmpty ? base : "\(base) — \(candidate.displayName)"
    }

    private var fallbackBinding: Binding<String> {
        Binding(
            get: { provider.preferences.fallbackInstanceID },
            set: { next in
                var prefs = provider.preferences
                prefs.fallbackInstanceID = next
                if next.isEmpty {
                    prefs.autoSwitchOnLimit = false
                    prefs.autoSwitchAfterFailures = 0
                }
                Task { await host.saveProviderPreferences(instance: provider.id, prefs) }
            }
        )
    }

    private var autoSwitchOnLimitBinding: Binding<Bool> {
        Binding(
            get: { provider.preferences.autoSwitchOnLimit },
            set: { next in
                var prefs = provider.preferences
                prefs.autoSwitchOnLimit = next
                Task { await host.saveProviderPreferences(instance: provider.id, prefs) }
            }
        )
    }

    private var failuresThresholdBinding: Binding<UInt32> {
        Binding(
            get: { provider.preferences.autoSwitchAfterFailures },
            set: { next in
                var prefs = provider.preferences
                prefs.autoSwitchAfterFailures = next
                Task { await host.saveProviderPreferences(instance: provider.id, prefs) }
            }
        )
    }

    private var idleCompactionBinding: Binding<String> {
        Binding(
            get: {
                let raw = provider.preferences.idleCompactionMode
                if raw == "auto" && !provider.capabilities.reportsCacheExpiry { return "ask" }
                return raw.isEmpty ? "ask" : raw
            },
            set: { next in
                var prefs = provider.preferences
                prefs.idleCompactionMode = next
                Task { await host.saveProviderPreferences(instance: provider.id, prefs) }
            }
        )
    }
}
