import SwiftUI
import VeilProtocol
import VeilUI

struct PowerSettings: View {
    @Environment(HostStore.self) private var host
    @State private var power = VPHostPower()
    let settings: VPHostSettings
    let save: (VPHostSettings) -> Void

    var body: some View {
        SettingsCard(title: "host.power", subtitle: "host.power.detail", scope: .host) {
            Picker("host.power.prevent", selection: Binding(get: { settings.sleepPolicy }, set: { mode in
                var next = settings
                next.sleepPolicy = mode
                save(next)
            })) {
                if settings.sleepPolicy == .unspecified { Text("host.power.unknown").tag(VPSleepPolicy.unspecified) }
                Text("host.power.active").tag(VPSleepPolicy.active)
                Text("host.power.plugged").tag(VPSleepPolicy.pluggedIn)
                Text("host.power.off").tag(VPSleepPolicy.never)
            }.disabled(settings.sleepPolicy == .unspecified)
            HStack {
                if power.hasExternalPower {
                    Text(power.externalPower ? "host.power.external" : "host.power.battery")
                }
                if power.hasBatteryPercent {
                    Text(verbatim: (Double(power.batteryPercent) / 100).formatted(.percent.precision(.fractionLength(0))))
                }
                Spacer()
                if power.preventingIdleSleep { Label("host.power.held", systemImage: "sun.max") }
            }.font(.callout).foregroundStyle(.secondary)
        }
        .task(id: settings.sleepPolicy) {
            while !Task.isCancelled {
                if let info: VPHostInfo = try? await host.request(.hostInfo, VPEmpty()), !Task.isCancelled { power = info.power }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
    }

}

struct NativeCompactionSetting: View {
    @Environment(HostStore.self) private var host
    let provider: VPProviderInstance
    @State private var input = ""

    private var value: UInt32? {
        if input.isEmpty { return 0 }
        guard let count = UInt32(input), (100_000...1_000_000).contains(count) else { return nil }
        return count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("agents.compact_window").font(.headline)
            HStack {
                TextField("agents.compact_default", text: $input)
                Button("agents.compact_save") {
                    guard let value else { return }
                    var prefs = provider.preferences
                    prefs.compactWindow = value
                    Task { await host.saveProviderPreferences(instance: provider.id, prefs) }
                }.disabled(value == nil || value == provider.preferences.compactWindow)
            }
            Text("agents.compact_detail").font(.caption).foregroundStyle(value == nil ? Color.orange : Color.secondary)
        }
        .padding(14).background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10))
        .onChange(of: provider.preferences.compactWindow, initial: true) { _, next in
            input = next == 0 ? "" : String(next)
        }
    }
}
