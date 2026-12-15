import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// What an agent card opens instead of growing.
enum AgentSheet: String, Identifiable {
    case output, details, diagnostics, environment, rename, apiKey, cloudAuth
    var id: String { rawValue }
}

/// The agent's tile, name and one line under it, at the top of its sheets.
private struct AgentSheetHeader: View {
    let provider: VPProviderInstance
    let subtitle: String?

    var body: some View {
        HStack(spacing: 12) {
            AgentTile(provider.driver, size: 44)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: VeilLabels.instance(provider)).font(.title3.weight(.semibold))
                if let subtitle {
                    Text(verbatim: subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

/// A setup step's whole terminal (ONB-03, ONB-04): live output and the way
/// out. Closing the sheet never touches the flow; only 取消 does. The login
/// page opens in the browser.
struct SetupOutputSheet: View {
    @Environment(\.dismiss) private var dismiss
    let provider: VPProviderInstance
    let setup: SetupStore
    var isLoginAttempt = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SetupProgress(provider: provider, setup: setup)
            HStack {
                Spacer()
                let closeKey: LocalizedStringKey = setup.isRunning ? (setup.setupStage == nil ? "agents.close" : "update.background") : "agents.done"
                if setup.isRunning {
                    Button(closeKey) { dismiss() }.keyboardShortcut(.cancelAction)
                } else {
                    Button(closeKey) { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(22)
        .frame(width: 640)
        // A new login can finish before the first render. Keep manually opened history readable.
        .onChange(of: setup.loginProgress, initial: isLoginAttempt) { _, login in
            if login == .verified || login == .cancelled { dismiss() }
        }
        .onChange(of: setup.flow?.phase) { old, phase in
            if setup.loginProgress == nil && setup.setupStage == nil && phase == .succeeded && (old == .verifying || old == .running) { dismiss() }
        }
        .onExitCommand { dismiss() }
    }
}

struct SetupBatchProgress: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let providers: [VPProviderInstance]

    var body: some View {
        VStack(alignment: .trailing) {
            ScrollView {
                VStack(spacing: 16) {
                    ForEach(providers, id: \.id) { provider in
                        SetupProgress(provider: provider, setup: host.setupStore(for: provider.id))
                        Divider()
                    }
                }.padding(4)
            }
            let updating = providers.contains { provider in
                let store = host.setupStore(for: provider.id)
                return store.isRunning && store.setupStage != nil
            }
            Button(updating ? "update.background" : "agents.close") { dismiss() }.keyboardShortcut(.cancelAction)
        }.padding(20).frame(width: 660, height: 500)
    }
}

private struct SetupProgress: View {
    @Environment(HostStore.self) private var host
    let provider: VPProviderInstance
    let setup: SetupStore
    @State private var expanded = false
    @State private var input = ""
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let login = setup.loginProgress {
                AgentSheetHeader(provider: provider, subtitle: VeilLabels.driver(provider.driver))
                LoginTaskDetails(provider: provider, setup: setup, phase: login)
            } else if let stage = setup.setupStage {
                AgentSheetHeader(provider: provider, subtitle: setup.startingSetup || setup.startFailed ? nil : setup.flow?.command)
                SetupTaskDetails(provider: host.shell.providers[provider.id] ?? provider, setup: setup, stage: stage)
            } else {
                HStack {
                    AgentSheetHeader(provider: provider, subtitle: setup.flow?.phaseText)
                    Spacer()
                    if setup.isRunning {
                        ProgressView().controlSize(.small)
                        Button("setup.action.cancel", role: .destructive) { Task { await host.cancelSetup(instance: provider.id) } }
                    }
                }
            }
            if let flow = setup.activePrompt, (!expanded || setup.setupStage == .input),
               flow.interaction == .confirm || flow.interaction == .line {
                Text(verbatim: setup.lastLine ?? "").textSelection(.enabled)
                HStack {
                    if flow.interaction == .confirm {
                        Button("setup.answer.no") { answer("n", flow) }
                        Button("setup.answer.yes") { answer("y", flow) }
                    } else {
                        TextField(String(localized: "setup.terminal.input"), text: $input)
                            .accessibilityLabel(Text(verbatim: setup.lastLine ?? String(localized: "setup.terminal.input")))
                            .focused($editing).onSubmit { answer(input, flow) }
                        Button("setup.terminal.send") { answer(input, flow) }
                    }
                }
            }
            if setup.loginProgress == nil && !setup.startingSetup && !setup.startFailed {
                let label: LocalizedStringKey = setup.setupStage == nil ? "setup.output.show" : "update.diagnostics"
                DisclosureGroup(label, isExpanded: $expanded) {
                    if expanded {
                        SetupTerminal(store: setup, height: setup.setupStage == nil ? 260 : 170).padding(.top, 6)
                    }
                }
                .accessibilityIdentifier("setup.diagnostics")
            }
        }
        .onChange(of: setup.activePrompt?.promptID, initial: true) {
            input = ""
            if setup.activePrompt?.interaction == .terminal { expanded = true }
            editing = setup.activePrompt?.interaction == .line
        }
        .onChange(of: setup.flow?.step, initial: true) {
            if setup.flow?.action == .configure { expanded = true }
        }
        .onChange(of: setup.flow?.phase, initial: true) {
            if setup.setupStage == nil && setup.flow?.phase == .failed { expanded = true }
        }
    }

    private func answer(_ value: String, _ flow: VPSetupFlow) {
        guard !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return }
        Task { await host.sendSetupInput(instance: provider.id, text: value + "\r", promptID: flow.promptID) }
    }
}

/// "Update all" (ONB-05): every official command and download source shown
/// before anything runs (C8), then each agent updates in its own visible
/// terminal flow on its card. Running threads keep their version (ONB-06).
struct UpdateAllSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let providers: [VPProviderInstance]
    @State private var rows: [(provider: VPProviderInstance, plan: VPSetupPlan)]?

    private var domains: [String] {
        guard let rows else { return [] }
        return Array(Set(rows.flatMap(\.plan.domains))).sorted()
    }

    @State private var started = false

    var body: some View {
        if started, let batch = rows {
            SetupBatchProgress(providers: batch.map(\.provider))
        } else {
            confirmation
        }
    }

    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("agents.update_all.title").font(.title3.weight(.semibold))
            Text("agents.update_all.explain").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let rows {
                if rows.isEmpty {
                    Text("agents.update_all.none").foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(rows, id: \.provider.id) { row in
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 9) {
                                        AgentTile(row.provider.driver, size: 26)
                                        Text(verbatim: VeilLabels.driver(row.provider.driver)).font(.system(size: 13, weight: .medium))
                                        if let source = row.provider.installSourceLabel {
                                            Text(verbatim: source).font(.callout).foregroundStyle(.secondary)
                                        }
                                    }
                                    UpdateVersions(current: row.provider.updateFromVersion, checked: row.provider.checkedUpdateVersion)
                                    ForEach(Array(row.plan.commands.enumerated()), id: \.offset) { _, command in
                                        Text(verbatim: command)
                                            .font(.system(size: 11.5, design: .monospaced))
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(8)
                                            .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 320)
                    if !domains.isEmpty {
                        Label { Text("setup.confirm.domains \(domains.joined(separator: ", "))") } icon: { Image(systemName: "network") }
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
            HStack {
                Spacer()
                Button("setup.confirm.cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("agents.update_all.run") { start() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(rows?.isEmpty != false)
            }
        }
        .padding(22)
        .frame(width: 560)
        .task { await load() }
    }

    /// The plan each card would confirm on its own; manual-only ones dropped,
    /// in case ownership or state moved since the button appeared.
    private func load() async {
        var rows: [(VPProviderInstance, VPSetupPlan)] = []
        for provider in providers {
            if let plan = await host.setupPlan(instance: provider.id), plan.action == .update, !plan.manual {
                rows.append((provider, plan))
            }
        }
        self.rows = rows
    }

    private func start() {
        guard let rows else { return }
        started = true
        Task {
            for row in rows { await host.startSetup(instance: row.provider.id, action: .update) }
        }
    }
}

/// "Manage" on a ready agent: everything the passive probe found (§5.4),
/// plus account management (rename, set default, add another, delete).
struct AgentDetailSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let provider: VPProviderInstance
    let refresh: () -> Void
    @State private var nameInput = ""
    @State private var savingName = false
    @State private var nameError: String?
    @State private var confirmDelete = false
    @State private var showAddAccount = false

    private var live: VPProviderInstance { host.shell.providers[provider.id] ?? provider }
    private var siblingCount: Int { host.shell.providers.values.filter { $0.driver == live.driver }.count }
    private var supportsAccounts: Bool { !live.isSynthetic && live.state != .unsupported }
    private var models: [VPModelInfo] { live.models.filter { !$0.hidden } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            AgentSheetHeader(provider: live, subtitle: VeilLabels.provider(live.state))
            Form {
                if supportsAccounts {
                    Section("agents.account.section") {
                        HStack(spacing: 8) {
                            TextField("agents.account.name", text: $nameInput)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { saveName() }
                            Button("agents.account.save") { saveName() }
                                .disabled(savingName || nameInput.trimmingCharacters(in: .whitespacesAndNewlines) == live.displayName)
                        }
                        if let nameError {
                            Text(verbatim: nameError)
                                .font(.caption)
                                .foregroundStyle(VeilTheme.danger)
                        }
                        if siblingCount > 1 {
                            LabeledContent("agents.account.default_status") {
                                if live.isDefault {
                                    Text("agents.detail.default").foregroundStyle(.secondary)
                                } else {
                                    Button("agents.account.set_default") {
                                        Task { await host.setDefaultProvider(instance: live.id) }
                                    }
                                }
                            }
                        }
                        HStack {
                            Button("agents.account.add_another") { showAddAccount = true }
                            if siblingCount > 1 {
                                Spacer()
                                Button("agents.account.delete", role: .destructive) { confirmDelete = true }
                            }
                        }
                    }
                }
                Section {
                    LabeledContent("agents.detail.version") { Text(verbatim: live.updateFromVersion) }
                    if !live.checkedUpdateVersion.isEmpty {
                        LabeledContent("update.checked") { Text(verbatim: live.checkedUpdateVersion) }
                    }
                    if !live.executablePath.isEmpty {
                        LabeledContent("agents.detail.path") {
                            Text(verbatim: (live.executablePath as NSString).abbreviatingWithTildeInPath)
                                .font(.system(size: 12, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                    }
                    if let source = live.installSourceLabel {
                        LabeledContent("agents.detail.source") { Text(verbatim: source) }
                    }
                    if live.checkedAtMs > 0 {
                        LabeledContent("agents.detail.checked") {
                            Text(Date(timeIntervalSince1970: TimeInterval(live.checkedAtMs) / 1000), format: .relative(presentation: .named))
                        }
                    }
                }
                if live.hasAccount {
                    Section("agents.detail.account") {
                        LabeledContent("agents.detail.account_kind") { Text(verbatim: VeilLabels.account(live.account)) }
                        ForEach(Array(live.account.usage.enumerated()), id: \.offset) { _, window in
                            LabeledContent {
                                Text(verbatim: VeilLabels.usageReset(window) ?? "")
                            } label: {
                                Text(verbatim: VeilLabels.usage(window))
                            }
                        }
                    }
                }
                if !models.isEmpty {
                    Section("agents.detail.models") {
                        ForEach(models, id: \.id) { model in
                            LabeledContent {
                                if model.isDefault { Text("agents.detail.default") }
                            } label: {
                                Text(verbatim: VeilLabels.model(model))
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Button("agents.refresh") { refresh() }
                Spacer()
                Button("agents.done") { dismiss() }.keyboardShortcut(.defaultAction).closeableByEscape { dismiss() }
            }
        }
        .padding(22)
        .frame(width: 520, height: 580)
        .onAppear { nameInput = live.displayName }
        .sheet(isPresented: $showAddAccount) {
            AddAccountSheet(initialDriver: live.driver).environment(host)
        }
        .alert("agents.account.delete.title", isPresented: $confirmDelete) {
            Button("agents.account.delete", role: .destructive) {
                Task {
                    if await host.deleteProvider(instance: live.id) { dismiss() }
                }
            }
            Button("setup.confirm.cancel", role: .cancel) {}
        } message: {
            Text("agents.account.delete.message \(VeilLabels.instance(live))")
        }
    }

    private func saveName() {
        let trimmed = nameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !savingName else { return }
        savingName = true
        nameError = nil
        Task {
            defer { savingName = false }
            do {
                let updated = try await host.updateProvider(instance: live.id, displayName: trimmed)
                nameInput = updated.displayName
            } catch let error as VPRemoteError {
                nameError = ErrorText.describe(error.error)
            } catch {
                nameError = VeilLabels.error(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }
}

/// Add a new isolated instance for any supported provider (PRV-08, PRV-14).
struct AddAccountSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let initialDriver: String?
    var onCreated: ((VPProviderInstance) -> Void)? = nil
    @State private var driver = ""
    @State private var displayName = ""
    @State private var editedName = false
    @State private var creating = false
    @State private var errorText: String?

    private var supportedDrivers: [VPProviderInstance] {
        var seen: Set<String> = []
        return AgentOrder.sorted(host.shell.providers.values).filter {
            !$0.isSynthetic && $0.state != .unsupported && seen.insert($0.driver).inserted
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("agents.account.add.title").font(.title3.weight(.semibold))
            Text("agents.account.add.explain").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Form {
                Picker("agents.account.provider", selection: $driver) {
                    ForEach(supportedDrivers, id: \.driver) { item in
                        Text(verbatim: VeilLabels.driver(item.driver)).tag(item.driver)
                    }
                }
                TextField("agents.account.name", text: $displayName, prompt: Text("agents.account.name_placeholder"))
                    .onChange(of: displayName) { _, newValue in
                        if !newValue.isEmpty && newValue != suggestedName(for: driver) { editedName = true }
                    }
            }
            .formStyle(.grouped)
            if let errorText {
                Text(verbatim: errorText)
                    .font(.callout)
                    .foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("setup.confirm.cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("agents.account.create") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(creating || driver.isEmpty || displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 460)
        .onAppear {
            let target = initialDriver.flatMap { id in supportedDrivers.first { $0.driver == id }?.driver }
                ?? supportedDrivers.first?.driver ?? ""
            driver = target
            if !target.isEmpty {
                displayName = suggestedName(for: target)
            }
        }
        .onChange(of: driver) { _, next in
            if !editedName, !next.isEmpty { displayName = suggestedName(for: next) }
            errorText = nil
        }
    }

    private func suggestedName(for driver: String) -> String {
        let base = VeilLabels.driver(driver)
        let existing = Set(host.shell.providers.values.filter { $0.driver == driver }.map { VeilLabels.instance($0).localizedLowercase })
        var n = max(2, host.shell.providers.values.filter { $0.driver == driver }.count + 1)
        while existing.contains("\(base) \(n)".localizedLowercase) { n += 1 }
        return "\(base) \(n)"
    }

    private func create() {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !creating, !driver.isEmpty, !trimmed.isEmpty else { return }
        creating = true
        errorText = nil
        Task {
            defer { creating = false }
            do {
                let created = try await host.createProvider(driver: driver, displayName: trimmed)
                onCreated?(created)
                dismiss()
            } catch let error as VPRemoteError {
                errorText = ErrorText.describe(error.error)
            } catch {
                errorText = VeilLabels.error(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }
}

struct RenameAccountSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let provider: VPProviderInstance
    @State private var displayName = ""
    @State private var saving = false
    @State private var errorText: String?

    private var trimmed: String { displayName.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            AgentSheetHeader(provider: provider, subtitle: VeilLabels.driver(provider.driver))
            TextField("agents.account.name", text: $displayName, prompt: Text("agents.account.name_placeholder"))
                .textFieldStyle(.roundedBorder)
                .onSubmit { save() }
            if let errorText {
                Text(verbatim: errorText)
                    .font(.callout)
                    .foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("setup.confirm.cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("agents.account.save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || (!provider.isDefault && trimmed.isEmpty))
            }
        }
        .padding(22)
        .frame(width: 420)
        .onAppear { displayName = provider.displayName }
    }

    private func save() {
        guard !saving, provider.isDefault || !trimmed.isEmpty else { return }
        saving = true
        errorText = nil
        Task {
            defer { saving = false }
            do {
                _ = try await host.updateProvider(instance: provider.id, displayName: trimmed)
                dismiss()
            } catch let error as VPRemoteError {
                errorText = ErrorText.describe(error.error)
            } catch {
                errorText = VeilLabels.error(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }
}

/// The environment check (ONB-08, §18.4) behind an error card's "View
/// Diagnostics": this agent's check first, then the rest.
struct DiagnosticsSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let instanceID: String
    let driver: String
    @State private var checks: [VPDiagnosticCheck]?
    @State private var failure: VPVeilError?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("diagnostics.title").font(.title3.weight(.semibold))
            Group {
                if let checks {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(ordered(checks), id: \.id) { row($0) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else if let failure {
                    Text(verbatim: ErrorText.describe(failure)).foregroundStyle(VeilTheme.danger)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(height: 300, alignment: .top)
            HStack {
                Button("diagnostics.run_again") { Task { await run() } }.disabled(checks == nil && failure == nil)
                Spacer()
                Button("agents.done") { dismiss() }.keyboardShortcut(.defaultAction).closeableByEscape { dismiss() }
            }
        }
        .padding(22)
        .frame(width: 540)
        .task { await run() }
    }

    private func run() async {
        checks = nil
        failure = nil
        do {
            let report: VPDoctorRunResponse = try await host.request(.doctorRun, VPEmpty())
            checks = report.checks
        } catch let error as VPRemoteError {
            failure = error.error
        } catch {
            failure = VPVeilError(code: VPErrorCode.connectionClosed)
        }
    }

    private func ordered(_ checks: [VPDiagnosticCheck]) -> [VPDiagnosticCheck] {
        let own = "provider.\(driver)"
        return checks.filter { $0.details["instance"] == instanceID || ($0.details["instance"] == nil && $0.id == own) }
            + checks.filter { !($0.details["instance"] == instanceID || ($0.details["instance"] == nil && $0.id == own)) }
    }

    private func row(_ check: VPDiagnosticCheck) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon(check.status)).foregroundStyle(color(check.status)).frame(width: 16)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: name(check)).font(.system(size: 13, weight: .medium))
                if let summary = summary(check) {
                    Text(verbatim: summary).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                if check.hasProblem {
                    Text(verbatim: ErrorText.describe(check.problem))
                        .font(.system(size: 12))
                        .foregroundStyle(check.status == .failed ? VeilTheme.danger : VeilTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func name(_ check: VPDiagnosticCheck) -> String {
        if check.id.hasPrefix("provider.") {
            if let custom = check.details["name"], !custom.isEmpty { return custom }
            let driverID = check.details["driver"] ?? String(check.id.dropFirst("provider.".count))
            return VeilLabels.driver(driverID)
        }
        switch check.id {
        case "base.git": return String(localized: "diagnostics.check.git")
        case "base.shell_environment": return String(localized: "diagnostics.check.shell")
        case "base.disk": return String(localized: "diagnostics.check.disk")
        default: return check.id
        }
    }

    /// The details the host sent that mean something to a person.
    private func summary(_ check: VPDiagnosticCheck) -> String? {
        var parts: [String] = []
        if let version = check.details["version"], !version.isEmpty { parts.append(String(localized: "agents.version \(version)")) }
        if let free = check.details["free_gb"] { parts.append(String(localized: "diagnostics.free_gb \(free)")) }
        if let shell = check.details["shell"] { parts.append(shell) }
        if let path = check.details["path"] { parts.append((path as NSString).abbreviatingWithTildeInPath) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func icon(_ status: VPCheckStatus) -> String {
        switch status {
        case .ok: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .failed: "xmark.octagon.fill"
        default: "minus.circle"
        }
    }

    private func color(_ status: VPCheckStatus) -> Color {
        switch status {
        case .ok: VeilTheme.added
        case .warning: VeilTheme.warning
        case .failed: VeilTheme.danger
        default: VeilTheme.tertiaryText
        }
    }
}

extension View {
    /// Sheets close on Esc as well as Return: SwiftUI wires one shortcut per
    /// button, so a zero-size twin carries the cancel action.
    func closeableByEscape(_ dismiss: @escaping () -> Void) -> some View {
        background(Button("") { dismiss() }.keyboardShortcut(.cancelAction).opacity(0).frame(width: 0, height: 0))
    }
}
