import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// The composer's model button. It opens the picker: agent, then model, then
/// the options that model publishes (THR-01, MA-20, MA-21).
struct ModelPickerButton: View {
    let provider: VPProviderInstance?
    let selection: VPModelSelection
    let presentation: PanelPresentation
    var multipleAccounts = false
    var selectedMember: VPTeamMember? = nil
    @State private var hovering = false

    private var model: VPModelInfo? { ModelCatalog.model(of: selection, in: provider) }

    var body: some View {
        Button { presentation.toggle() } label: {
            HStack(spacing: 5) {
                if let member = selectedMember {
                    MemberAvatarView(member.author, size: 15, animate: false)
                    Text(verbatim: member.name).foregroundStyle(VeilTheme.primaryText)
                        .truncationMode(.tail)
                } else {
                    if let provider { AgentLogo(provider.driver, size: 13).foregroundStyle(VeilTheme.primaryText) }
                    Text(verbatim: title).foregroundStyle(VeilTheme.primaryText)
                        .truncationMode(.middle)
                    if let effort = ModelCatalog.effort(of: selection, model: model) {
                        Text(verbatim: VeilLabels.effort(effort)).foregroundStyle(VeilTheme.composerSecondaryText)
                    }
                    if let tier { Text(verbatim: VeilLabels.serviceTier(tier)).foregroundStyle(VeilTheme.composerSecondaryText) }
                }
                Image(systemName: "chevron.up").font(.system(size: 8, weight: .bold)).foregroundStyle(VeilTheme.tertiaryText)
            }
            .font(.system(size: 12.5, weight: .medium))
            .lineLimit(1)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(Color.primary.opacity(presentation.isOpen ? 0.1 : hovering ? 0.06 : 0), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(Text("composer.model.help"))
        .accessibilityIdentifier("composer.model")
    }

    private var title: String {
        let account = provider.map(VeilLabels.instance)
        let modelTitle: String? = model.map(VeilLabels.model) ?? (selection.model.isEmpty ? nil : selection.model)
        if let modelTitle {
            if multipleAccounts, let account { return "\(account) · \(modelTitle)" }
            return modelTitle
        }
        return account ?? String(localized: "new.agent.none")
    }

    /// A tier other than the standard one, when the model offers it.
    private var tier: VPServiceTier? {
        let id = ModelCatalog.serviceTier(of: selection, model: model)
        return id.isEmpty ? nil : model?.serviceTiers.first { $0.id == id }
    }
}

/// Creation keeps model options in a compact footer. Running threads
/// keep a separate column for options and handoff details.
struct ModelPickerPanel: View {
    static func size(inThread: Bool) -> CGSize {
        inThread ? CGSize(width: 712, height: 408) : CGSize(width: 512, height: 352)
    }
    static let minHeight: CGFloat = 280

    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let selection: VPModelSelection
    let mode: VPRuntimeMode
    /// Choices apply to a running thread: another agent takes over with a handoff (MA-21).
    let inThread: Bool
    let change: (VPModelSelection) -> Void
    let changeMode: (VPRuntimeMode) -> Void
    /// Queue or steer for messages sent during a running turn, shown next to
    /// the speed tier. Nil when no turn is running or the agent cannot steer.
    var delivery: Binding<VPDelivery>? = nil
    /// Selected team member ID and handler when opened from creation inputs (MAC-16).
    var selectedMemberID: String? = nil
    var chooseMember: ((VPTeamMember) -> Void)? = nil
    /// Closes the panel; `true` gives the composer its focus back.
    let close: (Bool) -> Void

    private enum Browse: Hashable { case favorites, agent(String) }

    @AppStorage("picker.favorites") private var favoritesStored = ""
    @State private var current = VPModelSelection()
    @State private var browse: Browse = .favorites
    @State private var query = ""
    @State private var modelProviderID = ""
    @State private var refreshingCatalog = false
    @State private var highlighted: String?
    /// Set by keyboard moves and on opening; hovering never scrolls the list.
    @State private var scrollTarget: String?
    @State private var pendingSwitch: PendingSwitch?
    @State private var membersExpanded = false
    @Namespace private var railSelection

    private static let shortcutCount = 9

    private var providers: [VPProviderInstance] { ModelCatalog.ordered(host.shell.providers.values.filter(\.isOffered)) }
    private var driverCounts: [String: Int] { Dictionary(grouping: providers, by: \.driver).mapValues(\.count) }
    private var favorites: FavoriteModels { FavoriteModels(stored: favoritesStored) }
    private var selectedProvider: VPProviderInstance? { host.shell.providers[current.instanceID] }
    private var selectedModel: VPModelInfo? { ModelCatalog.model(of: current, in: selectedProvider) }
    private var browsedProvider: VPProviderInstance? {
        guard case let .agent(id) = browse else { return nil }
        return providers.first { $0.id == id }
    }
    private var searching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }
    private var modelProviders: [ModelPickerRows.ModelProvider] {
        guard let provider = browsedProvider, provider.isReady else { return [] }
        return ModelPickerRows.modelProviders(of: provider)
    }
    private var globalSearch: Bool { searching && modelProviderID.isEmpty }
    /// Lists that mix agents name each model's agent.
    private var showsAgentNames: Bool { globalSearch || browse == .favorites }

    /// Identity of what the model column lists; a new list starts at the top.
    private var listKey: String {
        if searching { return "search" }
        guard case let .agent(id) = browse else { return "favorites" }
        return "agent:\(id):\(modelProviderID)"
    }

    private var rows: [ModelPickerRow] {
        if globalSearch { return ModelPickerRows.search(query, in: providers, agentName: VeilLabels.instance, driverName: VeilLabels.driver) }
        guard let provider = browsedProvider else { return browse == .favorites ? favorites.rows(in: providers) : [] }
        guard provider.isReady else { return [] }
        if searching {
            return ModelPickerRows.search(query, in: [provider], modelProviderID: modelProviderID,
                                          agentName: VeilLabels.instance, driverName: VeilLabels.driver)
        }
        return ModelPickerRows.of(provider, modelProviderID: modelProviderID)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let pendingSwitch {
                confirmation(pendingSwitch)
            } else {
                picker
            }
        }
        .frame(width: Self.size(inThread: inThread).width)
        .frame(minHeight: Self.minHeight, maxHeight: Self.size(inThread: inThread).height)
        .onAppear(perform: prepare)
        .onChange(of: selection) {
            pendingSwitch = nil
            current = selection
        }
        .onChange(of: mode) { pendingSwitch = nil }
        .onChange(of: query) { reveal(rows.first?.id) }
        .onChange(of: modelProviderID) { reveal(rows.first { $0.isSelected(current) }?.id ?? rows.first?.id) }
        .onChange(of: modelProviders) {
            if !modelProviders.contains(where: { $0.id == modelProviderID }) { modelProviderID = "" }
        }
    }

    private var picker: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                rail.frame(width: 172)
                modelColumn.frame(width: inThread ? 300 : 340)
                if inThread {
                    Divider()
                    optionsColumn
                }
            }
            .frame(maxHeight: .infinity)
            Divider()
            if inThread {
                footer
            } else {
                if selectedMemberID == nil, selectedModel?.nonInteractiveApprovals == true {
                    Label("picker.account.limits", systemImage: "checkmark.shield")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                }
                creationFooter
            }
        }
    }

    // MARK: Agents

    private var rail: some View {
        let members = chooseMember == nil ? [] : host.team.members.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                RailRow(title: String(localized: "picker.favorites"), caption: nil, selected: !searching && browse == .favorites && selectedMemberID == nil, active: false,
                        namespace: railSelection) {
                    Image(systemName: "star.fill").font(.system(size: 12)).foregroundStyle(.yellow)
                } action: { show(.favorites) }
                if !members.isEmpty, let chooseMember {
                    RailRow(title: String(localized: "picker.members"), caption: nil, selected: false, active: false,
                            namespace: railSelection, expanded: membersExpanded) {
                        Image("PickerMembers").resizable().frame(width: 16, height: 16)
                    } action: {
                        withAnimation(.easeInOut(duration: 0.15)) { membersExpanded.toggle() }
                    }
                    .accessibilityRepresentation {
                        DisclosureGroup("picker.members", isExpanded: $membersExpanded) { EmptyView() }
                    }
                    if membersExpanded {
                        ForEach(members, id: \.id) { member in
                            RailRow(title: member.name, caption: member.duty.isEmpty ? nil : member.duty,
                                    selected: selectedMemberID == member.id, active: selectedMemberID == member.id,
                                    namespace: railSelection) {
                                MemberAvatarView(member.author, size: 16, animate: false)
                            } action: {
                                chooseMember(member)
                                finish()
                            }
                        }
                        .padding(.leading, 16)
                    }
                }
                Divider().padding(.horizontal, 8).padding(.vertical, 5)
                ForEach(providers, id: \.id) { provider in
                    RailRow(title: VeilLabels.instance(provider), caption: railCaption(for: provider),
                            selected: !globalSearch && browse == .agent(provider.id) && selectedMemberID == nil, active: selectedMemberID == nil && current.instanceID == provider.id,
                            namespace: railSelection) {
                        AgentLogo(provider.driver, size: 16)
                            .foregroundStyle(.primary)
                            .opacity(provider.isReady ? 1 : 0.45)
                            .overlay(alignment: .bottomTrailing) {
                                if !provider.isReady { Circle().fill(provider.statusTint).frame(width: 6, height: 6).offset(x: 2, y: 2) }
                            }
                    } action: { show(.agent(provider.id)) }
                }
            }
        }
        .padding(6)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(6)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("picker.agents"))
    }

    // MARK: Models

    private var modelColumn: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                PickerSearchField(text: $query, move: moveHighlight, submit: { if let row = highlightedRow { choose(row, close: true) } },
                                  cancel: finish, shortcut: { number in
                                      guard rows.indices.contains(number - 1) else { return false }
                                      choose(rows[number - 1], close: false)
                                      return true
                                  })
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 12)) }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tertiary)
                        .accessibilityLabel(Text("picker.search.clear"))
                }
                if !inThread, let provider = browsedProvider, provider.isReady, modelProviders.isEmpty, !globalSearch {
                    refreshButton(provider)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(Color.primary.opacity(0.06), in: Capsule())
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 8)
            if let provider = browsedProvider, (inThread && provider.isReady) || !modelProviders.isEmpty {
                providerFilter(provider)
            }
            Divider().padding(.horizontal, 10)
            if let note = switchNote { notice(note, icon: "arrow.left.arrow.right") }
            if !searching, let provider = browsedProvider, provider.isReady, provider.models.isEmpty {
                notice(String(localized: "picker.catalog.pending \(VeilLabels.instance(provider))"), icon: "clock")
            }
            Group {
                if !searching, let provider = browsedProvider, !provider.isReady {
                    unavailable(provider)
                } else if rows.isEmpty {
                    empty
                } else {
                    modelList
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .id(listKey)
            .transition(.opacity)
            if let provider = browsedProvider, provider.isReady, !globalSearch, (provider.usesModelProviders || !provider.capabilities.accountLoginTargets.isEmpty) {
                Divider().padding(.horizontal, 10)
                accountActions(provider)
            }
        }
    }

    /// Filtering is local to the list. The conversation changes only when a
    /// model is chosen, including via Return or a numbered shortcut.
    private func providerFilter(_ provider: VPProviderInstance) -> some View {
        HStack(spacing: 7) {
            Text("picker.providers")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .fixedSize()
            if modelProviders.count > 1 {
                ViewThatFits(in: .horizontal) {
                    providerPicker.pickerStyle(.segmented).fixedSize()
                    providerMenu
                }
            } else if let only = modelProviders.first {
                Text(verbatim: only.name).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            refreshButton(provider)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 7)
    }

    private func refreshButton(_ provider: VPProviderInstance) -> some View {
        Button {
            refreshingCatalog = true
            Task {
                defer { refreshingCatalog = false }
                await host.refreshModelCatalog(instance: provider.id)
            }
        } label: {
            Group {
                if refreshingCatalog { ProgressView().controlSize(.mini) }
                else { Image(systemName: "arrow.clockwise").font(.system(size: 12, weight: .medium)) }
            }
            .frame(width: 22, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(refreshingCatalog || host.connection != .connected)
        .help(Text("picker.catalog.refresh"))
        .accessibilityLabel(Text("picker.catalog.refresh"))
        .accessibilityIdentifier("picker.catalog.refresh")
    }

    private var providerPicker: some View {
        Picker("picker.providers", selection: $modelProviderID) {
            Text("picker.providers.all").tag("")
            ForEach(modelProviders) { option in Text(verbatim: option.name).tag(option.id) }
        }
        .labelsHidden()
        .controlSize(.small)
        .accessibilityIdentifier("picker.providers")
    }

    private var providerMenu: some View {
        Menu {
            providerPicker.pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                if let option = modelProviders.first(where: { $0.id == modelProviderID }) {
                    Text(verbatim: option.name).lineLimit(1).truncationMode(.middle)
                } else {
                    Text("picker.providers.all")
                }
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(VeilTheme.primaryText)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .accessibilityLabel(Text("picker.providers"))
        .accessibilityIdentifier("picker.providers")
    }

    @ViewBuilder private func accountActions(_ provider: VPProviderInstance) -> some View {
        if provider.usesModelProviders {
            HStack(spacing: 12) {
                Button("setup.action.configure_providers") {
                    close(false)
                    window.providerSetup = .modelProviders(provider)
                }
                if provider.isReady {
                    environmentButton(provider)
                }
            }
            .font(.system(size: 12, weight: .medium))
            .buttonStyle(.link)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
        } else {
            HStack(spacing: 12) {
                if provider.isReady {
                    Menu(provider.accountLoginTitle) {
                        AccountLoginButtons(provider: provider) { close(false) }
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                    environmentButton(provider)
                } else if !provider.loginRegions.isEmpty {
                    VStack(spacing: 10) {
                        AccountLoginButtons(provider: provider) { close(false) }
                    }
                } else {
                    AccountLoginButtons(provider: provider) { close(false) }
                }
            }
            .font(.system(size: 12, weight: .medium))
            .buttonStyle(.link)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
        }
    }

    private func environmentButton(_ provider: VPProviderInstance) -> some View {
        Button("picker.providers.configure") {
            close(false)
            window.providerSetup = .environment(provider)
        }
        .buttonStyle(.link)
        .font(.system(size: 12, weight: .medium))
    }

    private func notice(_ text: String, icon: String) -> some View {
        Label { Text(verbatim: text) } icon: { Image(systemName: icon) }
            .font(.system(size: 11.5))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(.horizontal, 8)
            .padding(.top, 8)
    }

    private var modelList: some View {
        let providerVisible = !showsAgentNames && (!modelProviderID.isEmpty || modelProviders.count == 1)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        modelRow(row, index: index, providerVisible: providerVisible).id(row.id)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
            }
            .onAppear { if let scrollTarget { proxy.scrollTo(scrollTarget, anchor: .center) } }
            .onChange(of: scrollTarget) { if let scrollTarget { proxy.scrollTo(scrollTarget) } }
        }
        .accessibilityLabel(Text("composer.model"))
    }

    /// Plan labels include the provider. Keep the full model name visible
    /// when the provider is already identified by the list or selected row.
    private func modelLabel(_ model: VPModelInfo, compact: Bool) -> String {
        let prefix = model.providerID + "/"
        guard compact, model.nonInteractiveApprovals, !model.providerID.isEmpty,
              model.id.hasPrefix(prefix), model.id.count > prefix.count else { return VeilLabels.model(model) }
        return String(model.id.dropFirst(prefix.count))
    }

    private func modelRow(_ row: ModelPickerRow, index: Int, providerVisible: Bool) -> some View {
        let selected = selectedMemberID == nil && row.isSelected(current)
        let favorite = favorites.contains(row)
        let isHighlighted = highlighted == row.id
        let shortcut = index < Self.shortcutCount ? index + 1 : nil
        return Button { choose(row, close: false) } label: {
            HStack(spacing: 7) {
                AgentLogo(row.provider.driver, size: 15).foregroundStyle(.primary)
                Text(verbatim: row.model.map { modelLabel($0, compact: providerVisible) }
                    ?? String(localized: "composer.model.default"))
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(row.model?.providerID.isEmpty == false ? .middle : .tail)
                    .layoutPriority(1)
                if showsAgentNames {
                    Text(verbatim: VeilLabels.instance(row.provider)).font(.system(size: 11.5)).foregroundStyle(.tertiary).lineLimit(1)
                }
                if selected {
                    Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.accentColor)
                }
                Spacer(minLength: 8)
                // Room for the star, which sits on top so it is its own button.
                Color.clear.frame(width: StarButton.size, height: StarButton.size)
                if let shortcut { Keycap(text: "⌘\(shortcut)") }
            }
            .padding(.leading, 10)
            .padding(.trailing, PickerRowStyle.trailing)
            .frame(height: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(PickerRowStyle(highlighted: isHighlighted, tracksHover: false))
        .simultaneousGesture(TapGesture(count: 2).onEnded { choose(row, close: true) })
        .overlay(alignment: .trailing) {
            if row.model != nil, isHighlighted || favorite {
                StarButton(on: favorite) { toggleFavorite(row) }
                    .padding(.trailing, PickerRowStyle.trailing + (shortcut == nil ? 0 : Keycap.width + 7))
            }
        }
        .onHover { if $0 { highlighted = row.id } }
        .help(Text(verbatim: row.model.map(VeilLabels.model) ?? VeilLabels.instance(row.provider)))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var empty: some View {
        VStack(spacing: 6) {
            Image(systemName: searching ? "magnifyingglass" : "star").font(.system(size: 20, weight: .light)).foregroundStyle(.tertiary)
            Text(searching ? "picker.search.empty" : "picker.favorites.empty").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            if !searching {
                Text("picker.favorites.hint").font(.system(size: 11.5)).foregroundStyle(.tertiary).multilineTextAlignment(.center)
            }
        }
        .padding(24)
    }

    private func unavailable(_ provider: VPProviderInstance) -> some View {
        VStack(spacing: 8) {
            if provider.state == .notLoggedIn, provider.usesModelProviders {
                Image(systemName: "person.2.badge.key").font(.system(size: 24)).foregroundStyle(VeilTheme.secondaryText)
                Text("providers.panel.title").font(.headline)
                Text("agents.providers.hint")
                    .font(.callout).foregroundStyle(.secondary)
                accountActions(provider)
                environmentButton(provider)
            } else if provider.state == .notLoggedIn, !provider.capabilities.accountLoginTargets.isEmpty {
                Image(systemName: "person.crop.circle").font(.system(size: 24)).foregroundStyle(VeilTheme.secondaryText)
                Text(provider.accountLoginTitle).font(.headline)
                Text(provider.loginRegions.isEmpty ? "picker.account.isolated" : "picker.account.region.hint")
                    .font(.callout).foregroundStyle(.secondary)
                let examples = provider.capabilities.appAccountModelExamples
                if !examples.isEmpty {
                    Text("picker.account_models.examples \(VeilLabels.list(examples))").font(.caption).foregroundStyle(.secondary)
                }
                accountActions(provider)
                environmentButton(provider)
            } else {
                unavailableStatus(provider)
            }
        }
        .multilineTextAlignment(.center)
        .padding(20)
    }

    @ViewBuilder private func unavailableStatus(_ provider: VPProviderInstance) -> some View {
        if [.checking, .installing, .loggingIn].contains(provider.state) {
            ProgressView().controlSize(.small)
        } else {
            Image(systemName: "exclamationmark.circle").font(.system(size: 22, weight: .light)).foregroundStyle(.secondary)
        }
        Text(verbatim: VeilLabels.providerState(provider)).font(.system(size: 13, weight: .medium)).foregroundStyle(.primary)
        Group {
            if provider.hasError { Text(verbatim: ErrorText.describe(provider.error)) } else { Text("picker.unavailable.hint") }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        Button("banner.open_agents") {
            finish()
            window.go(.agents)
        }
        .controlSize(.small)
        .padding(.top, 4)
    }

    // MARK: Options

    private var optionsColumn: some View {
        let isPlan = selectedModel?.nonInteractiveApprovals == true
        let levels = selectedModel?.efforts ?? []
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(isPlan && levels.isEmpty ? "picker.account.title" : "composer.effort")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                    .fixedSize()
                Spacer(minLength: 8)
                if let selectedModel {
                    Text(verbatim: modelLabel(selectedModel, compact: true))
                        .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .help(Text(verbatim: VeilLabels.model(selectedModel)))
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 48)
            Divider().padding(.horizontal, 10)
            if !levels.isEmpty || isPlan {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if !levels.isEmpty {
                            VStack(spacing: 1) {
                                ForEach(levels, id: \.self) { value in effortRow(value) }
                            }
                            .padding(6)
                        }
                        if isPlan {
                            if !levels.isEmpty { Divider().padding(.horizontal, 10) }
                            VStack(alignment: .leading, spacing: 8) {
                                Label("picker.account.availability", systemImage: "checkmark.shield")
                                Text("picker.account.limits")
                            }
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text("picker.no_options")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.snappy(duration: 0.2), value: current.model)
    }

    private func effortRow(_ value: String) -> some View {
        let chosen = ModelCatalog.effort(of: current, model: selectedModel) == value
        return Button { update(ModelCatalog.setting(VPSelectionOption.effort, to: value, in: current)) } label: {
            HStack {
                Text(verbatim: VeilLabels.effort(value)).font(.system(size: 13)).foregroundStyle(.primary)
                Spacer(minLength: 8)
                if chosen { Image(systemName: "checkmark").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.accentColor) }
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(PickerRowStyle())
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }

    private var creationFooter: some View {
        HStack(spacing: 12) {
            if selectedMemberID == nil, let model = selectedModel {
                Text(verbatim: modelLabel(model, compact: true))
                    .lineLimit(1).truncationMode(.middle)
                    .help(Text(verbatim: VeilLabels.model(model)))
                Spacer(minLength: 0)
                if !model.efforts.isEmpty {
                    Menu {
                        ForEach(model.efforts, id: \.self) { level in
                            Button {
                                update(ModelCatalog.setting(VPSelectionOption.effort, to: level, in: current))
                            } label: {
                                if ModelCatalog.effort(of: current, model: model) == level {
                                    Label(VeilLabels.effort(level), systemImage: "checkmark")
                                } else {
                                    Text(verbatim: VeilLabels.effort(level))
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("composer.effort")
                            if let effort = ModelCatalog.effort(of: current, model: model) {
                                Text(verbatim: VeilLabels.effort(effort))
                            }
                        }
                    }
                    .fixedSize()
                }
                if let tier = ModelCatalog.fastTier(of: model) {
                    fastToggle(model: model, tier: tier)
                } else if !model.serviceTiers.isEmpty {
                    Picker("picker.tier", selection: Binding(get: { ModelCatalog.serviceTier(of: current, model: model) },
                        set: { update(ModelCatalog.setting(VPSelectionOption.serviceTier, to: $0, in: current)) })) {
                        Text("picker.tier.standard").tag("")
                        ForEach(model.serviceTiers, id: \.id) { Text(verbatim: VeilLabels.serviceTier($0)).tag($0.id) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 110)
                }
            } else {
                Spacer()
            }
            Button("action.done", action: finish).buttonStyle(.borderedProminent)
        }
        .font(.system(size: 12, weight: .medium))
        .controlSize(.small)
        .padding(.horizontal, 12)
        .frame(height: 44)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let selectedModel, let fastTier = ModelCatalog.fastTier(of: selectedModel) {
                fastToggle(model: selectedModel, tier: fastTier)
            } else if let selectedModel, !selectedModel.serviceTiers.isEmpty {
                Picker(selection: Binding(get: { ModelCatalog.serviceTier(of: current, model: selectedModel) },
                                          set: { update(ModelCatalog.setting(VPSelectionOption.serviceTier, to: $0, in: current)) })) {
                    Text("picker.tier.standard").tag("")
                    ForEach(selectedModel.serviceTiers, id: \.id) { tier in Text(verbatim: VeilLabels.serviceTier(tier)).tag(tier.id) }
                } label: {
                    Text("picker.tier")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help(Text(verbatim: selectedModel.serviceTiers.filter { !$0.description_p.isEmpty }
                    .map { "\(VeilLabels.serviceTier($0)) — \($0.description_p)" }.joined(separator: "\n")))
            }
            deliveryPicker
            Spacer(minLength: 8)
            if let provider = selectedProvider {
                ModeMenu(modes: provider.capabilities.permissionModes.isEmpty ? [.supervised] : provider.capabilities.permissionModes,
                         mode: mode, support: provider.capabilities.modeSupport, bordered: true, change: changeMode)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 50)
    }

    /// Fast as a switch (THR-01): one tier only, off unless the user turns it
    /// on. Turning it off writes the standard tier explicitly, so a thread
    /// that ran fast returns to standard.
    @ViewBuilder private func fastToggle(model: VPModelInfo, tier: VPServiceTier) -> some View {
        let toggle = Toggle(isOn: Binding(get: { ModelCatalog.serviceTier(of: current, model: model) == tier.id },
                                          set: { update(ModelCatalog.settingFast($0, tier: tier, in: current)) })) {
            Text(verbatim: VeilLabels.serviceTier(tier))
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .fixedSize()
        if tier.description_p.isEmpty {
            toggle
        } else {
            toggle.help(Text(verbatim: tier.description_p))
        }
    }

    /// Queue or interject for the next message during a running turn. The
    /// composer hands the binding in only then, so the footer's control
    /// appears and disappears with the turn.
    @ViewBuilder private var deliveryPicker: some View {
        if let delivery {
            Picker(selection: delivery) {
                Text("composer.queue").tag(VPDelivery.queue)
                Text("composer.steer").tag(VPDelivery.steer)
            } label: { EmptyView() }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .fixedSize()
            .help(Text("composer.delivery"))
        }
    }

    // MARK: Actions

    private var highlightedRow: ModelPickerRow? { rows.first { $0.id == highlighted } ?? rows.first }

    private func prepare() {
        current = selection
        membersExpanded = selectedMemberID != nil
        if providers.contains(where: { $0.id == selection.instanceID }) {
            browse = .agent(selection.instanceID)
        } else if let first = providers.first {
            browse = .agent(first.id)
        }
        #if DEBUG
        // Screenshots: `-VeilPickerBrowse favorites|<driver>`, `-VeilPickerQuery text`.
        let defaults = UserDefaults.standard
        if let target = defaults.string(forKey: "VeilPickerBrowse") {
            browse = target == "favorites" ? .favorites : providers.first { $0.driver == target }.map { .agent($0.id) } ?? browse
        }
        if let text = defaults.string(forKey: "VeilPickerQuery") { query = text }
        #endif
        reveal(rows.first { $0.isSelected(selection) }?.id ?? rows.first?.id)
        // Model lists are the agents' own: read them again when they are old.
        let stale = Int64(Date().addingTimeInterval(-600).timeIntervalSince1970 * 1000)
        for provider in providers where provider.isReady && provider.checkedAtMs < stale {
            Task { await host.refreshProviders(instance: provider.id) }
        }
    }

    private func show(_ next: Browse) {
        query = ""
        modelProviderID = ""
        withAnimation(.snappy(duration: 0.22)) { browse = next }
        reveal(rows.first { $0.isSelected(current) }?.id ?? rows.first?.id)
    }

    private func reveal(_ id: String?) {
        highlighted = id
        scrollTarget = id
    }

    private func update(_ next: VPModelSelection) {
        guard next != current || selectedMemberID != nil else { return }
        current = next
        change(next)
    }

    private struct PendingSwitch: Equatable {
        let rowID: String
        let model: String
        let message: String
        let mode: VPRuntimeMode
        let close: Bool
    }

    /// Clicks, double clicks, Return and numbered shortcuts all pass through
    /// this gate. A refreshed catalog or default can invalidate the confirmation.
    private func choose(_ row: ModelPickerRow, close: Bool, approved: PendingSwitch? = nil) {
        guard pendingSwitch == approved else { return }
        let diff = ModelPickerSwitchDiff.compare(from: selectedProvider, to: row.provider, mode: mode, inThread: inThread)
        if let nextMode = diff.fallbackMode {
            let request = PendingSwitch(rowID: row.id, model: row.model.map(VeilLabels.model) ?? String(localized: "composer.model.default"),
                                        message: modeNotice(row.provider, nextMode: nextMode, native: diff.nativeModeLabel),
                                        mode: nextMode, close: close)
            guard request == approved else {
                pendingSwitch = request
                return
            }
        }
        pendingSwitch = nil
        update(ModelCatalog.choose(row.model, of: row.provider, from: current))
        highlighted = row.id
        if close { finish() }
    }

    /// The picker is a transient NSPanel. Presenting another window would
    /// dismiss it, so replace its contents until the user explicitly chooses.
    private func confirmation(_ request: PendingSwitch) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("picker.switch.confirm_title", systemImage: "lock.shield")
                .font(.title3.weight(.semibold))
                .foregroundStyle(VeilTheme.primaryText)
            Text(verbatim: request.model)
                .font(.headline)
                .lineLimit(2)
                .truncationMode(.middle)
            Text(verbatim: request.message)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Spacer()
                Button("action.cancel", role: .cancel) { pendingSwitch = nil }
                    .keyboardShortcut(.cancelAction)
                Button("picker.switch.confirm") {
                    guard let row = rows.first(where: { $0.id == request.rowID }) else {
                        pendingSwitch = nil
                        return
                    }
                    choose(row, close: request.close, approved: request)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("picker.switch.confirm")
            }
            .padding(.top, 6)
        }
        .frame(width: 460)
        .padding(24)
    }

    private func modeNotice(_ target: VPProviderInstance, nextMode: VPRuntimeMode, native: String?) -> String {
        let name = VeilLabels.instance(target)
        let source = VeilLabels.mode(mode)
        let destination = ModeChangeConfirmation.label(nextMode, native: native)
        if !inThread, target.preferences.defaultRuntimeMode == nextMode, target.capabilities.permissionModes.contains(nextMode) {
            return String(localized: "picker.switch.default \(name) \(source) \(destination)")
        }
        return String(localized: "picker.switch.mode \(name) \(source) \(destination)")
    }

    private func finish() {
        close(true)
        window.focusComposer()
    }

    /// Before a thread moves to another agent (MA-21, MA-25): it gets the
    /// thread's context, and modes, tools, attachments, or slash commands it lacks are disclosed.
    private var switchNote: String? {
        guard let target = showsAgentNames ? highlightedRow?.provider : browsedProvider,
              target.isReady, target.id != current.instanceID else { return nil }
        let name = VeilLabels.instance(target)
        let diff = ModelPickerSwitchDiff.compare(from: selectedProvider, to: target, mode: mode, inThread: inThread)
        var parts: [String] = []
        if let fallback = diff.fallbackMode {
            parts.append(modeNotice(target, nextMode: fallback, native: diff.nativeModeLabel))
        }
        guard inThread else { return parts.first }
        parts.append(String(localized: "picker.switch.context \(name)"))
        if diff.losesMCP {
            parts.append(String(localized: "picker.switch.no_mcp \(name)"))
        }
        if diff.losesImageInput {
            parts.append(String(localized: "picker.switch.no_images \(name)"))
        }
        if diff.losesSlashCommands {
            parts.append(String(localized: "picker.switch.no_slash \(name)"))
        } else if diff.losesCompaction {
            parts.append(String(localized: "picker.switch.no_compact \(name)"))
        }
        return parts.joined(separator: " ")
    }

    private func railCaption(for provider: VPProviderInstance) -> String? {
        guard provider.isReady else { return VeilLabels.providerState(provider) }
        guard (driverCounts[provider.driver] ?? 1) > 1 else { return nil }
        if provider.hasAccount { return VeilLabels.account(provider.account) }
        if provider.isDefault { return String(localized: "agents.detail.default") }
        let driverName = VeilLabels.driver(provider.driver)
        if !provider.displayName.isEmpty, !provider.displayName.localizedStandardContains(driverName) {
            return driverName
        }
        return nil
    }

    private func toggleFavorite(_ row: ModelPickerRow) {
        var next = favorites
        next.toggle(row)
        withAnimation(.snappy(duration: 0.2)) { favoritesStored = next.stored }
    }

    private func moveHighlight(_ delta: Int) {
        guard !rows.isEmpty else { return }
        let index = rows.firstIndex { $0.id == highlighted } ?? (delta > 0 ? -1 : rows.count)
        reveal(rows[min(max(index + delta, 0), rows.count - 1)].id)
    }
}

/// APR-08 for entry points outside the floating model picker. Keep the
/// proposed action separate from the draft until the user accepts it.
@MainActor
struct ModeChangeConfirmation {
    let message: String
    let apply: () -> Void

    init(from current: VPRuntimeMode, to next: VPRuntimeMode, target: VPProviderInstance, selection: VPModelSelection,
         apply: @escaping () -> Void) {
        let model = VeilLabels.selectionModel(selection, in: target)
        let name = [VeilLabels.instance(target), model].filter { !$0.isEmpty }.joined(separator: " · ")
        let destination = Self.label(next, native: target.capabilities.modeSupport.nativeModeLabel(for: next))
        message = String(localized: "picker.switch.permission \(name) \(VeilLabels.mode(current)) \(destination)")
        self.apply = apply
    }

    static func label(_ mode: VPRuntimeMode, native: String?) -> String {
        let label = VeilLabels.mode(mode)
        // Keep the adapter's full configuration string in the mode details.
        guard let native, !native.isEmpty, native != label, !native.contains("="), !native.contains(";"),
              native.count <= 40 else { return label }
        return "\(label) (\(native))"
    }
}

extension View {
    func confirmModeChange(_ pending: Binding<ModeChangeConfirmation?>) -> some View {
        alert("picker.switch.permission_title",
              isPresented: Binding(get: { pending.wrappedValue != nil }, set: { if !$0 { pending.wrappedValue = nil } }),
              presenting: pending.wrappedValue) { change in
            Button("action.cancel", role: .cancel) {}
            Button("picker.switch.apply") { change.apply() }
        } message: { change in
            Text(verbatim: change.message)
        }
    }
}
