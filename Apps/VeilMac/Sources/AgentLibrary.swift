import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

enum AgentLibrarySection: String, CaseIterable, Sendable {
    case skills, mcp

    var title: LocalizedStringKey { self == .skills ? "library.skills" : "library.mcp" }
    var icon: Image { self == .skills ? Image(systemName: "puzzlepiece.extension") : Image(.mcpMark) }
}

@MainActor @Observable
final class AgentLibraryModel {
    var catalog = VPAgentLibrary()
    var loaded = false
    var saving = false
    var error: String?
    var testing: Set<String> = []
    var results: [String: Result<[String], VPRemoteError>] = [:]
    var testedAt: [String: Date] = [:]
    var batchTesting = false

    func detach() {
        catalog = VPAgentLibrary()
        loaded = false
        results.removeAll()
        testedAt.removeAll()
        batchTesting = false
        error = nil
    }

    func load(_ host: HostStore) async {
        do {
            let response: VPAgentLibrary = try await host.request(.environmentList, VPLibraryRequest())
            if response.revision >= catalog.revision || !loaded { catalog = response }
            loaded = true
            error = nil
        } catch { self.error = Self.message(error) }
    }

    @discardableResult
    func save(_ host: HostStore, _ operation: VPOp<VPLibraryRequest, VPAgentLibrary>, _ request: VPLibraryRequest) async -> Bool {
        guard !saving else { return false }
        saving = true
        defer { saving = false }
        var request = request
        request.revision = catalog.revision
        do {
            let response: VPAgentLibrary = try await host.request(operation, request)
            catalog = response
            error = nil
            results[request.id] = nil
            testedAt[request.id] = nil
            return true
        } catch {
            if (error as? VPRemoteError)?.error.code == VPErrorCode.libraryConflict { await load(host) }
            self.error = Self.message(error)
            return false
        }
    }

    func test(_ host: HostStore, id: String) async {
        guard testing.insert(id).inserted else { return }
        defer { testing.remove(id) }
        do {
            let result: VPMcpTestResult = try await host.request(.mcpTest, VPLibraryRequest.with { $0.id = id })
            results[id] = .success(result.tools)
            testedAt[id] = Date()
        } catch let failure as VPRemoteError {
            results[id] = .failure(failure)
            testedAt[id] = Date()
        } catch {
            self.error = Self.message(error)
        }
    }

    func testAll(_ host: HostStore) async {
        guard !batchTesting else { return }
        batchTesting = true
        defer { batchTesting = false }
        var ids: [String] = []
        if catalog.hasBuiltinMcp, catalog.builtinMcp.available {
            ids.append(catalog.builtinMcp.name)
        }
        ids.append(contentsOf: catalog.servers.filter(\.isActiveAnywhere).map(\.id))
        for id in ids {
            await test(host, id: id)
        }
    }

    func saveBatch(_ host: HostStore, imports: [MCPImport]) async -> [String] {
        var createdIDs: [String] = []
        for item in imports {
            let existingIDs = Set(catalog.servers.map(\.id))
            let request = VPLibraryRequest.with {
                $0.server = item.server
                $0.secrets = item.fields
            }
            guard await save(host, .mcpPut, request) else { break }
            if let created = catalog.servers.first(where: { !existingIDs.contains($0.id) }) {
                createdIDs.append(created.id)
            }
        }
        return createdIDs
    }

    static func message(_ error: Error) -> String {
        VeilLabels.error((error as? VPRemoteError)?.error ?? VPVeilError(code: VPErrorCode.connectionClosed))
    }
}

private enum Resource: Identifiable {
    case skill(VPSkill), server(VPMcpServer)
    var id: String { switch self { case .skill(let s): s.id; case .server(let s): s.id } }
    var name: String { switch self { case .skill(let s): s.name; case .server(let s): s.name } }
    var enabled: Bool { switch self { case .skill(let s): s.enabled; case .server(let s): s.enabled } }
    var excluded: [String] { switch self { case .skill(let s): s.excludedInstances; case .server(let s): s.excludedInstances } }
    var projectOverrides: [String: Bool] { switch self { case .skill(let s): s.projectOverrides; case .server(let s): s.projectOverrides } }
    var isActiveAnywhere: Bool { switch self { case .skill(let s): s.isActiveAnywhere; case .server(let s): s.isActiveAnywhere } }
    var isSkill: Bool { if case .skill = self { return true }; return false }
    var detail: String {
        switch self {
        case .skill(let s): s.summary
        case .server(let s): s.fullEndpoint
        }
    }
    func supported(_ row: VPAgentEnvironment) -> Bool {
        switch self {
        case .skill: row.skills
        case .server(let s): s.supports(row)
        }
    }

    @MainActor
    func update(_ host: HostStore, enabled: Bool? = nil, instance: String? = nil, projectOverrides: [String: Bool]? = nil) {
        var ids = Set(excluded)
        if let instance, !ids.insert(instance).inserted { ids.remove(instance) }
        var request = VPLibraryRequest()
        request.id = id
        switch self {
        case .skill(var skill):
            skill.enabled = enabled ?? skill.enabled
            skill.excludedInstances = ids.sorted()
            if let projectOverrides { skill.projectOverrides = projectOverrides }
            request.skill = skill
        case .server(var server):
            server.enabled = enabled ?? server.enabled
            server.excludedInstances = ids.sorted()
            if let projectOverrides { server.projectOverrides = projectOverrides }
            request.server = server
        }
        Task { await host.agentLibrary.save(host, isSkill ? .skillPut : .mcpPut, request) }
    }
}

extension View {
    /// Both the sidebar pages and the per-agent sheet need fresh assignments after reconnecting.
    func loadAgentLibrary(from host: HostStore) -> some View {
        let providers = AgentOrder.sorted(host.shell.providers.values)
        return task(id: host.connection == .connected ? providers.map { [$0.id, $0.version, $0.error.code] } : nil) {
            if host.connection == .connected { await host.agentLibrary.load(host) }
        }
    }
}

struct AgentLibraryPage: View {
    @Environment(HostStore.self) private var host
    let section: AgentLibrarySection
    @State private var search = ""
    @State private var editor: Resource?
    @State private var removal: Resource?
    @State private var expanded = Set<String>()
    @State private var builtinExpanded = true

    private var library: AgentLibraryModel { host.agentLibrary }
    private var skills: Bool { section == .skills }
    private var builtinProviders: [VPProviderInstance] {
        AgentOrder.sorted(library.catalog.builtinMcp.instanceIds.compactMap { host.shell.providers[$0] })
    }
    private var builtin: VPBuiltinMcpServer? {
        guard !skills, library.catalog.hasBuiltinMcp else { return nil }
        let server = library.catalog.builtinMcp
        let fields = [server.name, String(localized: "library.builtin"), String(localized: "library.builtin.detail")]
            + server.tools + builtinProviders.map { VeilLabels.instance($0) }
        return search.isEmpty || fields.contains { $0.localizedCaseInsensitiveContains(search) } ? server : nil
    }
    private var resources: [Resource] {
        let all = skills ? library.catalog.skills.map(Resource.skill) : library.catalog.servers.map(Resource.server)
        return all.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.detail.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        Group {
            if section == .mcp {
                MCPPage()
            } else {
                VStack(spacing: 0) {
                    TopBar {
                        GlobalPageTitle(image: section.icon, title: section.title)
                    } trailing: {
                        ChromeButton("arrow.clockwise", help: "library.refresh") {
                            Task { await library.load(host) }
                        }
                        .disabled(host.connection != .connected || library.saving)
                    }
                    content
                }
                .loadAgentLibrary(from: host)
            }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(String(localized: "library.search"), text: $search).textFieldStyle(.plain)
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).accessibilityLabel(Text("library.clear"))
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 7).frame(maxWidth: 280)
                .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8))
                Spacer()
                Button {
                    if skills { importSkill() }
                    else { editor = .server(.with { $0.enabled = true }) }
                } label: {
                    Label { Text(LocalizedStringKey(skills ? "library.import" : "library.add")) } icon: { Image(systemName: "plus") }
                }.buttonStyle(PrimaryCapsuleStyle()).disabled(!library.loaded || library.saving)
            }
            Text("library.scope").foregroundStyle(VeilTheme.secondaryText).font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if let error = library.error { Text(verbatim: error).foregroundStyle(VeilTheme.danger).textSelection(.enabled) }
            if !library.loaded && library.error == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if let builtin {
                            builtinRow(builtin)
                            Divider()
                        }
                        ForEach(resources) { item in
                            row(item)
                            Divider()
                        }
                        if resources.isEmpty && builtin == nil {
                            if !search.isEmpty {
                                ContentUnavailableView.search(text: search).frame(maxWidth: .infinity)
                            } else {
                                ContentUnavailableView {
                                    Label { Text(LocalizedStringKey(skills ? "library.skills.empty" : "library.mcp.empty")) }
                                        icon: { skills ? Image(systemName: "folder") : section.icon }
                                } description: { Text(LocalizedStringKey(skills ? "library.skills.hint" : "library.mcp.hint")) }
                                .frame(maxWidth: .infinity, minHeight: 238)
                            }
                        }
                    }.padding(.horizontal, 2)
                }
            }
        }
        .frame(maxWidth: 940).padding(.horizontal, 22).padding(.top, 14)
        .disabled(host.connection != .connected)
        .sheet(item: $editor) { item in
            switch item {
            case .skill(let skill): SkillPreviewSheet(skill: skill)
            case .server(let server): MCPServerEditor(server: server)
            }
        }
        .alert("library.remove.title", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }), presenting: removal) { item in
            Button("library.remove", role: .destructive) {
                Task { await library.save(host, item.isSkill ? .skillDelete : .mcpDelete, .with { $0.id = item.id }) }
            }
            Button("setup.confirm.cancel", role: .cancel) {}
        } message: { item in Text("library.remove.detail \(item.name)") }
    }

    private func builtinRow(_ server: VPBuiltinMcpServer) -> some View {
        let providers = builtinProviders
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Button {
                    builtinExpanded.toggle()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: builtinExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 14, height: 26)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 7) {
                                MCPIcon(artwork: .mcpBuiltin, size: 18)
                                Text("library.builtin").font(.headline)
                                Text(verbatim: server.name).font(.system(.callout, design: .monospaced))
                                    .foregroundStyle(VeilTheme.secondaryText)
                            }
                            if !server.available {
                                Text("library.builtin.unavailable").foregroundStyle(VeilTheme.warning)
                            } else if server.tools.isEmpty {
                                Text("library.builtin.noTools").foregroundStyle(VeilTheme.warning)
                            } else {
                                Text("library.builtin.detail").foregroundStyle(VeilTheme.secondaryText)
                            }
                        }
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("mcp.builtin.disclosure")
                Spacer(minLength: 0)
                if server.available {
                    Text("library.builtin.count \(server.tools.count)").foregroundStyle(.secondary).fixedSize()
                    if library.testing.contains(server.name) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("library.test") {
                            builtinExpanded = true
                            Task { await library.test(host, id: server.name) }
                        }.buttonStyle(SecondaryCapsuleStyle()).accessibilityIdentifier("mcp.builtin.test")
                    }
                }
            }
            if builtinExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    if server.available, let result = library.results[server.name] {
                        switch result {
                        case .success(let tools):
                            Label("library.tools \(tools.count)", systemImage: "checkmark.circle").foregroundStyle(.green)
                        case .failure(let failure):
                            Text(verbatim: VeilLabels.error(failure.error)).foregroundStyle(VeilTheme.danger)
                        }
                    }
                    if !providers.isEmpty {
                        Text("library.assignments").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 155), alignment: .leading)], alignment: .leading, spacing: 10) {
                            ForEach(providers, id: \.id) { provider in
                                HStack(spacing: 7) {
                                    AgentLogo(provider.driver, size: 16).accessibilityHidden(true)
                                    Text(verbatim: VeilLabels.instance(provider)).lineLimit(1)
                                }
                                .help(VeilLabels.instance(provider) + " · " + VeilLabels.providerState(provider))
                            }
                        }
                    }
                    if !server.tools.isEmpty {
                        Text("library.builtin.tools").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                            .padding(.top, providers.isEmpty ? 0 : 8)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 188), alignment: .leading)], alignment: .leading, spacing: 7) {
                            ForEach(server.tools, id: \.self) { name in
                                Text(verbatim: name).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                            }
                        }
                    }
                }.padding(.leading, 26)
            }
        }.padding(.vertical, 14)
    }

    @ViewBuilder private func row(_ item: Resource) -> some View {
        let open = expanded.contains(item.id)
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center, spacing: 12) {
                Button {
                    if open { expanded.remove(item.id) } else { expanded.insert(item.id) }
                } label: {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 14, height: 26)
                }.buttonStyle(.plain).accessibilityLabel(Text("library.assignments"))
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Button { editor = item } label: { Text(verbatim: item.name).font(.headline) }.buttonStyle(.plain)
                        if !item.projectOverrides.isEmpty {
                            mcpBadge("library.project_overrides.badge \(item.projectOverrides.count)", tint: VeilTheme.accent)
                        }
                    }
                    Text(verbatim: item.detail).font(.callout).foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }
                Spacer()
                if case let .skill(skill) = item, !skill.sourcePath.isEmpty {
                    Button {
                        Task {
                            await library.save(host, .skillPut, .with {
                                $0.id = skill.id
                                $0.refreshFromSource = true
                            })
                        }
                    } label: {
                        Label("library.refresh_source", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(library.saving || host.connection != .connected)
                    .help(Text(verbatim: skill.sourcePath))
                }
                if case let .server(server) = item {
                    if library.testing.contains(item.id) { ProgressView().controlSize(.small) }
                    else {
                        Button("library.test") {
                            expanded.insert(item.id)
                            Task { await library.test(host, id: server.id) }
                        }.buttonStyle(SecondaryCapsuleStyle())
                    }
                }
                Toggle("library.enabled", isOn: Binding(get: { item.enabled }, set: { item.update(host, enabled: $0) }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small).disabled(library.saving)
                Menu {
                    Button(LocalizedStringKey(item.isSkill ? "library.preview" : "library.edit")) { editor = item }
                    if case let .skill(skill) = item {
                        if !skill.sourcePath.isEmpty {
                            Button("library.refresh_source") {
                                Task {
                                    await library.save(host, .skillPut, .with {
                                        $0.id = skill.id
                                        $0.refreshFromSource = true
                                    })
                                }
                            }
                        }
                        Button("library.replace") { importSkill(replacing: item.id) }
                    }
                    Button("library.remove", role: .destructive) { removal = item }
                } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel(Text("library.actions"))
            }
            if open {
                if let result = library.results[item.id] {
                    switch result {
                    case .success(let tools):
                        Label("library.tools \(tools.count)", systemImage: "checkmark.circle").foregroundStyle(.green)
                        if !tools.isEmpty {
                            Text(verbatim: tools.joined(separator: "  ·  ")).font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    case .failure(let failure): Text(verbatim: VeilLabels.error(failure.error)).foregroundStyle(VeilTheme.danger)
                    }
                }
                Text("library.assignments").font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), alignment: .leading)], alignment: .leading, spacing: 9) {
                    let environments = Dictionary(uniqueKeysWithValues: library.catalog.environments.map { ($0.instanceID, $0) })
                    ForEach(AgentOrder.sorted(library.catalog.environments.compactMap { host.shell.providers[$0.instanceID] }), id: \.id) { provider in
                        if let env = environments[provider.id], item.supported(env) {
                            Toggle(isOn: Binding(get: { !item.excluded.contains(env.instanceID) },
                                                 set: { _ in item.update(host, instance: env.instanceID) })) {
                                Text(verbatim: VeilLabels.instance(provider))
                            }.toggleStyle(.checkbox).disabled(library.saving || !item.isActiveAnywhere)
                        }
                    }
                }
                if !library.catalog.environments.contains(where: item.supported) {
                    Text("library.no.compatible").foregroundStyle(.secondary)
                }
                if item.isSkill {
                    ProjectOverridesEditor(
                        globalEnabled: item.enabled,
                        overrides: item.projectOverrides,
                        projects: Array(host.shell.projects.values),
                        disabled: library.saving || host.connection != .connected,
                        onChange: { updated in
                            item.update(host, projectOverrides: updated)
                        }
                    )
                    .padding(.top, 6)
                }
            }
        }.padding(.vertical, 14)
    }

    private func importSkill(replacing id: String = "") {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let path = panel.url?.path else { return }
        Task { await library.save(host, .skillPut, .with { $0.id = id; $0.importPath = path }) }
    }
}

private struct SkillPreviewSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let skill: VPSkill
    @State private var markdown = ""
    @State private var refreshing = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(verbatim: skill.name).font(.title2.weight(.semibold))
                Spacer()
                if !skill.sourcePath.isEmpty {
                    Button {
                        Task {
                            refreshing = true
                            defer { refreshing = false }
                            if await host.agentLibrary.save(host, .skillPut, .with {
                                $0.id = skill.id
                                $0.refreshFromSource = true
                            }) {
                                await loadPreview()
                            }
                        }
                    } label: {
                        Label("library.refresh_source", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                    .disabled(refreshing || host.agentLibrary.saving || host.connection != .connected)
                }
            }
            LabeledContent("library.source") { Text(verbatim: skill.source) }
            if !skill.sourcePath.isEmpty {
                LabeledContent("library.source_path") {
                    Text(verbatim: skill.sourcePath)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            ScrollView {
                Text(verbatim: markdown).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }.background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 8))
            HStack { Spacer(); Button("agents.done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(22).frame(width: 610, height: 500)
            .task { await loadPreview() }
    }

    private func loadPreview() async {
        do {
            let result: VPSkillPreview = try await host.request(.skillPreview, VPLibraryRequest.with { $0.id = skill.id })
            markdown = result.markdown
        } catch { markdown = AgentLibraryModel.message(error) }
    }
}

struct AgentEnvironmentSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let provider: VPProviderInstance
    let setup: SetupStore
    @State private var console = false
    private var library: AgentLibraryModel { host.agentLibrary }
    private var resources: [Resource] { library.catalog.skills.map(Resource.skill) + library.catalog.servers.map(Resource.server) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                AgentTile(provider.driver, size: 36)
                Text(verbatim: VeilLabels.instance(provider)).font(.title2.weight(.semibold))
                Spacer()
                Button("agents.done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            if let error = library.error { Text(verbatim: error).foregroundStyle(VeilTheme.danger) }
            if let row = library.catalog.environments.first(where: { $0.instanceID == provider.id }) {
                if row.isolated {
                    Label("library.isolated", systemImage: "lock.shield").font(.headline)
                    Text(verbatim: row.home).font(.system(.caption, design: .monospaced)).textSelection(.enabled).foregroundStyle(.secondary)
                    Button("library.configure") {
                        Task {
                            if !setup.isRunning { await host.startSetup(instance: provider.id, action: .configure) }
                            console = true
                        }
                    }.buttonStyle(SecondaryCapsuleStyle())
                    Form {
                        Section {
                            grant("library.git", row, \.gitConfig)
                            grant("library.ssh", row, \.sshAgent)
                            grant("library.npm", row, \.npmConfig)
                        } header: { Text("library.grants") } footer: { Text("library.grants.hint") }
                        Section {
                            let list = resources.filter { $0.supported(row) && $0.isActiveAnywhere }
                            let service = library.catalog.builtinMcp
                            if service.instanceIds.contains(provider.id) {
                                LabeledContent {
                                    if !service.available { Text("library.builtin.unavailable").foregroundStyle(VeilTheme.warning) }
                                    else if service.tools.isEmpty { Text("library.builtin.noTools").foregroundStyle(VeilTheme.warning) }
                                    else { Text("library.builtin.automatic").foregroundStyle(.secondary) }
                                } label: {
                                    Label { Text("library.builtin") } icon: { MCPIcon(artwork: .mcpBuiltin, size: 18) }
                                }
                            } else if list.isEmpty { Text("library.none").foregroundStyle(.secondary) }
                            ForEach(list) { item in
                                Toggle(isOn: Binding(get: { !item.excluded.contains(provider.id) },
                                                     set: { _ in item.update(host, instance: provider.id) })) {
                                    switch item {
                                    case .skill(let skill):
                                        Label { Text(verbatim: skill.name) } icon: { Image(systemName: "doc.text") }
                                    case .server(let server):
                                        let entry = library.catalog.mcpCatalog.first { $0.compatID == server.compatID }
                                        Label { Text(verbatim: server.displayName(entry: entry)) } icon: {
                                            MCPIcon(artwork: server.artwork, size: 18)
                                        }
                                    }
                                }
                            }
                        } header: { Text("library.assignments") } footer: { Text("library.scope") }
                    }.formStyle(.grouped).disabled(library.saving)
                } else {
                    Text(verbatim: VeilLabels.error(VPVeilError(code: row.reason))).foregroundStyle(VeilTheme.warning)
                }
            } else if !library.loaded { ProgressView() }
            else { Text("library.no.compatible") }
            Spacer(minLength: 0)
        }
        .frame(width: 520, height: 500).padding(22)
        .loadAgentLibrary(from: host)
        .sheet(isPresented: $console) { SetupOutputSheet(provider: provider, setup: setup) }
    }

    private func grant(_ label: LocalizedStringKey, _ row: VPAgentEnvironment,
                       _ key: WritableKeyPath<VPAgentEnvironment, Bool>) -> some View {
        Toggle(label, isOn: Binding(get: { row[keyPath: key] }, set: { value in
            var changed = row
            changed[keyPath: key] = value
            Task { await library.save(host, .environmentPut, .with { $0.environment = changed }) }
        }))
    }
}
