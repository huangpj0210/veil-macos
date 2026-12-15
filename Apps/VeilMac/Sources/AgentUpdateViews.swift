import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension VPProviderInstance {
    var installSourceLabel: String? {
        installedAppVersion.isEmpty ? VeilLabels.installSource(installSource) : String(localized: "agents.macos_app")
    }

    var manualUpdateHint: Bool {
        state == .cannotAutoUpdate || installSource == .versionManager || installSource == .unknown
    }

    var updateRequirement: String {
        let reason: String
        if let minimum = error.args["minimum"], !minimum.isEmpty, !version.isEmpty {
            reason = String(localized: "agents.version_too_low \(version) \(minimum)")
        } else {
            reason = VeilLabels.provider(.versionTooLow)
        }
        return String(localized: "update.required \(reason)")
    }
}

extension AgentSetupProgress.Stage {
    func title(install: Bool) -> Text {
        let key: LocalizedStringKey
        switch self {
        case .starting: key = install ? "install.starting" : "update.starting"
        case .running: key = install ? "install.running" : "update.running"
        case .homebrew: key = "update.homebrew"
        case .checking: key = "update.checking"
        case .downloading: key = install ? "install.downloading" : "update.downloading"
        case .installing: return Text(verbatim: VeilLabels.installingAgent(isInstall: install))
        case .authorizing: key = "install.authorizing"
        case .input: key = install ? "install.input" : "update.input"
        case .verifying: key = "setup.phase.verifying"
        case .succeeded: key = install ? "install.succeeded" : "update.succeeded"
        case .failed: key = install ? "install.failed" : "update.failed"
        case .cancelled: key = install ? "install.cancelled" : "update.cancelled"
        }
        return Text(key)
    }

    var symbol: String {
        switch self {
        case .succeeded: "checkmark.circle.fill"
        case .cancelled: "stop.circle"
        default: "exclamationmark.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .input: VeilTheme.warning
        case .failed: VeilTheme.danger
        case .succeeded: VeilTheme.added
        case .cancelled: VeilTheme.secondaryText
        default: VeilTheme.accent
        }
    }
}

struct UpdateVersions: View {
    let current: String
    let checked: String
    var reported: String?
    var manual = false

    private var versionLabel: Text {
        if reported != nil { return Text(verbatim: VeilLabels.reportedVersion(isInstall: false)) }
        return checked.isEmpty ? Text("update.destination") : Text("update.checked")
    }

    var body: some View {
        HStack(spacing: 14) {
            column(Text("update.current"), current, fallback: "update.unknown")
            Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityHidden(true)
            column(versionLabel, reported ?? checked, fallback: manual ? "update.unknown" : "update.unconfirmed")
        }
        .padding(12)
        .background(VeilTheme.accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
        .accessibilityElement(children: .combine)
    }

    private func column(_ label: Text, _ version: String, fallback: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            label.font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if version.isEmpty {
                Text(fallback).font(.callout).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(verbatim: version).font(.headline.monospacedDigit()).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension SetupStore {
    func statusTitle(_ stage: AgentSetupProgress.Stage) -> Text {
        if startFailed { return isInstall ? Text("install.notConfirmed") : Text("update.notConfirmed") }
        if cancelling { return isInstall ? Text("install.cancelling") : Text("update.cancelling") }
        if isInstall && flow?.stepAction == .login && stage == .failed { return Text("install.loginFailed") }
        return stage.title(install: isInstall)
    }
}

struct SetupReportedVersion: View {
    let version: String
    let isInstall: Bool

    var body: some View {
        LabeledContent {
            Text(verbatim: version).monospacedDigit()
        } label: {
            Text(verbatim: VeilLabels.reportedVersion(isInstall: isInstall))
        }
        .accessibilityElement(children: .combine)
    }
}

struct SetupStatusLabel: View {
    let setup: SetupStore
    let stage: AgentSetupProgress.Stage

    var body: some View {
        HStack(spacing: 6) {
            if setup.isRunning && stage != .input {
                ProgressView().controlSize(.small).accessibilityHidden(true)
            } else {
                Image(systemName: stage.symbol).accessibilityHidden(true)
            }
            setup.statusTitle(stage)
                .font(.callout.weight(.semibold))
        }
        .foregroundStyle(stage.tint)
        .accessibilityElement(children: .combine)
    }
}

/// Only the time label ticks. Download values change exclusively on PTY output.
struct SetupMetrics: View {
    let setup: SetupStore
    let stage: AgentSetupProgress.Stage

    var body: some View {
        let transfer = stage == .downloading ? setup.progress.transfer : nil
        let percent = stage == .downloading ? setup.progress.downloadPercent : nil
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if let transfer {
                    Text("update.bytes \(transfer.received) \(transfer.total)")
                        .foregroundStyle(VeilTheme.primaryText)
                }
                if let percent {
                    Text(Double(percent) / 100, format: .percent)
                }
                Spacer(minLength: 0)
                if let flow = setup.flow, !setup.startingSetup, flow.startedAtMs > 0 {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        if let elapsed = AgentSetupProgress.elapsed(for: flow, at: context.date) {
                            let time = elapsed.formatted(.time(pattern: elapsed >= .seconds(3600) ? .hourMinuteSecond : .minuteSecond))
                            Text("update.elapsed \(time)").foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .font(.callout.monospacedDigit())
            if let transfer {
                ProgressView(value: percent.map { Double($0) / 100 } ?? transfer.fraction)
                    .progressViewStyle(.linear)
                    .accessibilityLabel(Text("update.downloading"))
                    .accessibilityValue(Text("update.bytes \(transfer.received) \(transfer.total)"))
            } else if let percent {
                ProgressView(value: Double(percent), total: 100)
                    .progressViewStyle(.linear)
                    .accessibilityLabel(Text("update.downloading"))
            }
        }
    }
}

struct SetupTaskDetails: View {
    @Environment(HostStore.self) private var host
    let provider: VPProviderInstance
    let setup: SetupStore
    let stage: AgentSetupProgress.Stage
    private struct Retry: Identifiable {
        let id = UUID()
        let plan: VPSetupPlan
        let target: String
    }
    @State private var retry: Retry?
    @State private var noPlan = false
    @State private var confirmStop = false
    private var stopTitle: LocalizedStringKey { setup.isInstall ? "install.stop" : "update.stop" }
    private var help: LocalizedStringKey {
        if stage == .input { return setup.isInstall ? "install.respond" : "update.respond" }
        if stage == .authorizing { return "install.authorizationHelp" }
        return setup.isInstall ? "install.background" : "update.backgroundHelp"
    }
    @State private var refreshing = false
    @AccessibilityFocusState private var statusFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SetupStatusLabel(setup: setup, stage: stage)
                    .accessibilityFocused($statusFocused)
                    .onChange(of: stage) {
                        if !setup.isRunning || stage == .input { statusFocused = true }
                    }
                Spacer()
                if setup.isRunning {
                    if setup.flow?.phase == .running && !setup.startingSetup {
                        Button(stopTitle, role: .destructive) { confirmStop = true }
                            .disabled(setup.cancelling || host.connection != .connected)
                            .alert(setup.isInstall ? "install.stopQuestion" : "update.stopQuestion", isPresented: $confirmStop) {
                                Button(setup.isInstall ? "install.keep" : "update.keep", role: .cancel) {}
                                Button(stopTitle, role: .destructive) {
                                    guard setup.flow?.phase == .running else { return }
                                    Task { await host.cancelSetup(instance: provider.id) }
                                }
                            } message: { Text("update.stopHelp") }
                    }
                } else {
                    if stage == .failed || stage == .cancelled {
                        Button("setup.reviewRetry") { reviewRetry() }
                            .disabled(refreshing || host.connection != .connected)
                    }
                    Button("agents.refresh") {
                        refreshing = true
                        Task {
                            _ = await host.checkAgentUpdates(instance: provider.id)
                            refreshing = false
                        }
                    }
                    .disabled(refreshing || host.connection != .connected)
                }
            }
            if setup.isRunning {
                if setup.isInstall {
                    if let flow = setup.flow, !setup.startingSetup, flow.step > 0, flow.steps > 1 {
                        Text("install.step \(Int(flow.step)) \(Int(flow.steps))").font(.callout)
                    }
                    if let reported = setup.progress.reportedVersion {
                        SetupReportedVersion(version: reported, isInstall: setup.isInstall)
                    } else if stage != .authorizing {
                        Text("install.versionPending").font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    let checked = setup.progress.checkedVersion.isEmpty ? provider.checkedUpdateVersion : setup.progress.checkedVersion
                    UpdateVersions(current: setup.progress.current.isEmpty ? provider.updateFromVersion : setup.progress.current,
                                   checked: checked, reported: setup.progress.reportedVersion)
                    if let reported = setup.progress.reportedVersion, !checked.isEmpty, reported != checked {
                        Text("update.changed \(checked)").font(.callout).foregroundStyle(.secondary)
                    }
                }
                SetupMetrics(setup: setup, stage: stage)
                Text(help)
                    .foregroundStyle(.secondary)
            } else {
                if stage == .failed, !setup.startFailed, let flow = setup.flow, flow.hasError {
                    failureReason(flow.error).textSelection(.enabled)
                }
                LabeledContent("update.current") {
                    if provider.state == .notInstalled { Text("agents.engine.not_installed") }
                    else if provider.updateFromVersion.isEmpty { Text("update.unknown") }
                    else { Text(verbatim: provider.updateFromVersion).monospacedDigit() }
                }
                if !setup.progress.target.isEmpty && setup.progress.target != provider.updateFromVersion {
                    if let reported = setup.progress.reportedVersion {
                        SetupReportedVersion(version: reported, isInstall: setup.isInstall)
                    } else {
                        LabeledContent("update.checked") { Text(verbatim: setup.progress.target).monospacedDigit() }
                    }
                }
                Text(nextStep).foregroundStyle(.secondary)
                if noPlan { Text("setup.noRetry").foregroundStyle(VeilTheme.warning) }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: stage) { noPlan = false }
        .sheet(item: $retry) { item in
            SetupConfirmSheet(provider: provider, plan: item.plan, loginTarget: item.target) {
                Task { await host.startSetup(instance: provider.id, action: item.plan.action, loginTarget: item.target) }
            }
        }
    }

    /// Never rerun a saved command. Re-plan against the post-exit probe,
    /// including a possible switch from install to login or manual update.
    private func reviewRetry() {
        let target = setup.isInstall ? setup.loginTarget : ""
        let updating = !setup.isInstall
        refreshing = true
        Task {
            defer { refreshing = false }
            guard let plan = await host.setupPlan(instance: provider.id, loginTarget: target, forUpdate: updating),
                  !setup.isRunning, plan.canRetry(after: updating ? .update : .install) else {
                noPlan = true
                return
            }
            noPlan = false
            retry = Retry(plan: plan, target: target)
        }
    }

    @ViewBuilder private func failureReason(_ error: VPVeilError) -> some View {
        switch error.code {
        case VPErrorCode.setupStepFailed:
            if let code = error.args["code"] {
                if code == "spawn" { Text(setup.isInstall ? "install.spawn" : "update.spawn") }
                else if Int(code) != nil { Text("setup.exit \(code)") }
            }
        case VPErrorCode.setupNotReady:
            if provider.state == .versionTooLow { Text(verbatim: provider.updateRequirement) }
            else { Text("update.verifyFailed") }
        default:
            Text(verbatim: VeilLabels.error(error))
        }
    }

    private var nextStep: LocalizedStringKey {
        if setup.startFailed { return setup.isInstall ? "install.startFailed" : "update.startFailed" }
        if setup.isInstall {
            if provider.state == .notLoggedIn {
                return provider.usesModelProviders ? "install.connect" : "agents.log_in_hint"
            }
            if stage == .cancelled || stage == .failed { return "install.retryHelp" }
            return provider.isReady ? "setup.phase.succeeded" : "update.recheck"
        }
        switch stage {
        case .cancelled: return "update.afterCancel"
        case .failed: return "update.afterFailure"
        default:
            if provider.state == .notLoggedIn {
                return provider.usesModelProviders ? "agents.providers.hint" : "agents.log_in_hint"
            }
            if !setup.progress.current.isEmpty && provider.updateFromVersion == setup.progress.current {
                return "update.unchanged"
            }
            if provider.updateFromVersion.isEmpty || !provider.checkedUpdateVersion.isEmpty ||
                setup.progress.reportedVersion.map({ $0 != provider.updateFromVersion }) == true {
                return "update.recheck"
            }
            return "update.afterSuccess"
        }
    }
}
