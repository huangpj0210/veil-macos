import SwiftUI
import VeilProtocol
import VeilUI

/// Thread execution limits (MA-01), reply language (I18N-08), and local new-thread defaults.
struct SettingsWorkflowSection: View {
    @Environment(HostStore.self) private var host
    @State private var showOrchestration = false
    @Binding var settings: VPHostSettings?
    let hostConnected: Bool
    let loading: Bool
    let save: (VPHostSettings) -> Void
    let retry: () -> Void

    @AppStorage("new.last.mode") private var defaultModeRaw = VPRuntimeMode.autoAcceptEdits.rawValue
    @AppStorage("new.last.worktree") private var defaultWorktree = false
    @AppStorage("startup.route") private var startupRoute = "home"

    private static let selectableModes: [VPRuntimeMode] = [
        .supervised,
        .autoAcceptEdits,
        .auto,
        .fullAccess,
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsCard(
                title: "settings.parallel",
                subtitle: "settings.parallel.explain",
                scope: .host,
                requiresHost: true,
                hostConnected: hostConnected,
                loading: loading,
                retry: retry
            ) {
                if let settings {
                    SettingsRow(
                        "settings.parallel.global",
                        description: "settings.parallel.global.desc"
                    ) {
                        concurrencyControl(value: settings.globalConcurrency, field: \.globalConcurrency)
                    }

                    Divider().overlay(VeilTheme.separator)

                    SettingsRow(
                        "settings.parallel.project",
                        description: "settings.parallel.project.desc"
                    ) {
                        concurrencyControl(value: settings.perProjectConcurrency, field: \.perProjectConcurrency)
                    }
                }
            }

            if host.isConnected {
                SettingsCard(title: "orchestration.title", subtitle: "orchestration.description", scope: .host) {
                    if let settings, settings.hasSummaryMode {
                        SettingsRow("summary.mode", description: "summary.detail") {
                            Picker("summary.mode", selection: Binding(get: { settings.summaryMode }, set: { mode in
                                var next = settings
                                next.summaryMode = mode
                                save(next)
                            })) {
                                Text("summary.device").tag("device")
                                Text("summary.utility").tag("utility")
                                Text("summary.off").tag("off")
                            }.labelsHidden()
                        }
                        if settings.summaryMode == "utility" {
                            Text("summary.cost").font(.callout).foregroundStyle(.orange)
                        }
                    }
                    SettingsRow("orchestration.roles") {
                        Button("orchestration.configure") { showOrchestration = true }
                            .sheet(isPresented: $showOrchestration) { OrchestrationEditor() }
                    }
                }
            }

            SettingsCard(
                title: "settings.reply_language",
                subtitle: "settings.reply_language.explain",
                scope: .host,
                requiresHost: true,
                hostConnected: hostConnected,
                loading: loading,
                retry: retry
            ) {
                if settings != nil {
                    SettingsRow("settings.reply_language.label") {
                        Picker("settings.reply_language.label", selection: replyLanguageBinding) {
                            Text("settings.reply_language.system").tag(VPReplyLanguage.system)
                            Text("settings.reply_language.zh_hans").tag(VPReplyLanguage.zhHans)
                            Text("settings.reply_language.en").tag(VPReplyLanguage.en)
                            Text("settings.reply_language.match").tag(VPReplyLanguage.matchUser)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .fixedSize()
                    }
                }
            }

            SettingsCard(
                title: "settings.startup",
                subtitle: "settings.startup.explain",
                scope: .device
            ) {
                SettingsRow("settings.startup.route") {
                    Picker("settings.startup.route", selection: $startupRoute) {
                        Text("settings.startup.home").tag("home")
                        Text("settings.startup.last").tag("last")
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
            }

            SettingsCard(
                title: "settings.thread_defaults",
                subtitle: "settings.thread_defaults.explain",
                scope: .device
            ) {
                SettingsRow(
                    "settings.thread_defaults.mode",
                    description: "settings.thread_defaults.mode.desc"
                ) {
                    Picker("settings.thread_defaults.mode", selection: $defaultModeRaw) {
                        ForEach(Self.selectableModes, id: \.rawValue) { mode in
                            Text(verbatim: VeilLabels.mode(mode)).tag(mode.rawValue)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 170)
                }

                Divider().overlay(VeilTheme.separator)

                SettingsRow(
                    "settings.thread_defaults.workspace",
                    description: "settings.thread_defaults.workspace.desc"
                ) {
                    Picker("settings.thread_defaults.workspace", selection: $defaultWorktree) {
                        Text("new.workspace.main").tag(false)
                        Text("new.workspace.worktree").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
            }
        }
    }

    private func concurrencyControl(value: UInt32, field: WritableKeyPath<VPHostSettings, UInt32>) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: "\(value)")
                .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(VeilTheme.primaryText)
                .frame(minWidth: 32, minHeight: 22)
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.border))
            Stepper("", value: concurrencyBinding(field), in: 1...16)
                .labelsHidden()
        }
    }

    private func concurrencyBinding(_ field: WritableKeyPath<VPHostSettings, UInt32>) -> Binding<Int> {
        Binding(
            get: { Int(settings?[keyPath: field] ?? 1) },
            set: { value in
                guard var next = settings else { return }
                next[keyPath: field] = UInt32(value)
                save(next)
            }
        )
    }

    private var replyLanguageBinding: Binding<VPReplyLanguage> {
        Binding(
            get: {
                let raw = settings?.replyLanguage ?? .unspecified
                return raw == .unspecified ? .system : raw
            },
            set: { value in
                guard var next = settings else { return }
                next.replyLanguage = value
                save(next)
            }
        )
    }
}
