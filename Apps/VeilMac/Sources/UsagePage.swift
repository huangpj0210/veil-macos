import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// PRV-09. Subscription limits belong to an instance, independently of the
/// current conversation, its context window and its per-turn token counts.
struct UsagePage: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window

    @AppStorage("usage.viewMode") private var viewModeRaw = UsageViewMode.card.rawValue
    @AppStorage("usage.groupMode") private var groupModeRaw = UsageGroupMode.grouped.rawValue
    @AppStorage("usage.sortOrder") private var sortOrderRaw = UsageSortOrder.default.rawValue

    @State private var kpiFilter: UsageKPIFilter = .all
    @State private var driverFilter: String?
    @State private var searchText = ""
    @State private var collapsedDrivers: Set<String> = []
    @State private var expandedCardWindows: Set<String> = []
    @State private var expandedListRows: Set<String> = []
    @State private var othersExpanded = false

    private var store: UsageStore { host.usage }

    private var viewMode: UsageViewMode {
        get { UsageViewMode(rawValue: viewModeRaw) ?? .card }
        nonmutating set { viewModeRaw = newValue.rawValue }
    }

    private var groupMode: UsageGroupMode {
        get { UsageGroupMode(rawValue: groupModeRaw) ?? .grouped }
        nonmutating set { groupModeRaw = newValue.rawValue }
    }

    private var sortOrder: UsageSortOrder {
        get { UsageSortOrder(rawValue: sortOrderRaw) ?? .default }
        nonmutating set { sortOrderRaw = newValue.rawValue }
    }

    var body: some View {
        let providers = AgentOrder.sorted(host.shell.providers.values.filter { !$0.isSynthetic })
        let driverCounts = Dictionary(grouping: providers, by: \.driver).mapValues(\.count)
        let queryable = providers.filter(\.canQueryUsage)
        let active = queryable.filter { store.records[$0.id]?.failure != .notLoggedIn }
        let activeDriverCounts = Dictionary(grouping: active, by: \.driver).mapValues(\.count)
        let activeDrivers = orderedDrivers(in: active)
        let others = providers.filter { $0.isReady && !$0.capabilities.accountUsage }
        let visibleLoadingCount = active.filter { store.records[$0.id]?.loading == true }.count

        VStack(spacing: 0) {
            TopBar {
                HStack(spacing: 10) {
                    GlobalPageTitle(image: Image(systemName: NavigationSymbol.usage), title: "usage.title")
                    if !active.isEmpty {
                        Text("usage.auto_refresh")
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                    }
                }
            } trailing: {
                HStack(spacing: 14) {
                    Button("usage.manage") { window.go(.agents) }
                        .buttonStyle(.plain)
                        .foregroundStyle(VeilTheme.link)

                    if !active.isEmpty {
                        Button {
                            store.refreshAll(queryable)
                        } label: {
                            HStack(spacing: 5) {
                                if visibleLoadingCount > 0 {
                                    ProgressView().controlSize(.mini)
                                    Text("usage.refreshing_count \(visibleLoadingCount)")
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                    Text("usage.refresh_all")
                                }
                            }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                        .keyboardShortcut("r")
                        .disabled(visibleLoadingCount > 0 || host.connection != .connected)
                        .accessibilityIdentifier("usage.refreshAll")
                    }
                }
            }

            if active.isEmpty && others.isEmpty {
                ContentUnavailableView("usage.no_agents", systemImage: NavigationSymbol.usage)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    let now = context.date
                    let filtered = UsageMetrics.filteredAndSorted(
                        providers: active,
                        records: store.records,
                        kpiFilter: kpiFilter,
                        driverFilter: driverFilter,
                        search: searchText,
                        sortBy: sortOrder,
                        now: now
                    )

                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            if !active.isEmpty {
                                kpiStrip(active: active, driverCount: activeDrivers.count, now: now)
                                controlToolbar(active: active, activeDrivers: activeDrivers, activeDriverCounts: activeDriverCounts)
                                activeContent(
                                    filtered: filtered,
                                    driverCounts: driverCounts,
                                    activeDriverCounts: activeDriverCounts,
                                    now: now
                                )
                            }

                            if !others.isEmpty {
                                othersSection(others: others, hasActive: !active.isEmpty)
                            }
                        }
                        .frame(maxWidth: 1120, alignment: .leading)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 16)
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .onChange(of: activeDrivers) { _, drivers in
            if let driverFilter, !drivers.contains(driverFilter) {
                self.driverFilter = nil
            }
        }
    }

    // MARK: - KPI Overview Strip

    private func kpiStrip(active: [VPProviderInstance], driverCount: Int, now: Date) -> some View {
        let severities = active.map { UsageMetrics.severity(for: store.records[$0.id], now: now) }
        let attentionCount = severities.filter { $0 == .warning || $0 == .exhausted }.count
        let resetSoonCount = active.filter {
            UsageMetrics.resetsSoon(store.records[$0.id]?.response?.account, now: now)
        }.count
        let issueCount = severities.filter { $0 == .error || $0 == .pastReset }.count
        let hasLoading = severities.contains(.loading)
        let hasMissingData = severities.contains { $0 == .loading || $0 == .empty }
        let hasQuotaWindows = active.contains { !(store.records[$0.id]?.response?.account.usage.isEmpty ?? true) }

        let attentionSubtitle: String?
        if attentionCount > 0 {
            attentionSubtitle = String(localized: "usage.kpi.attention.sub")
        } else if !hasMissingData && issueCount == 0 && hasQuotaWindows {
            attentionSubtitle = String(localized: "usage.kpi.attention.empty")
        } else {
            attentionSubtitle = nil
        }

        let issuesSubtitle: String?
        if issueCount > 0 {
            issuesSubtitle = String(localized: "usage.kpi.issues.sub")
        } else if hasLoading {
            issuesSubtitle = String(localized: "usage.loading")
        } else if hasMissingData {
            issuesSubtitle = nil
        } else {
            issuesSubtitle = String(localized: "usage.kpi.issues.empty")
        }

        return LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 10)], spacing: 10) {
            kpiTile(
                filter: .all,
                title: "usage.kpi.active.title",
                count: active.count,
                subtitle: String(localized: "usage.kpi.active.sub \(driverCount)"),
                tint: VeilTheme.primaryText
            )
            kpiTile(
                filter: .attention,
                title: "usage.kpi.attention.title",
                count: attentionCount,
                subtitle: attentionSubtitle,
                tint: attentionCount > 0 ? VeilTheme.warning : VeilTheme.tertiaryText
            )
            kpiTile(
                filter: .resetSoon,
                title: "usage.kpi.reset_soon.title",
                count: resetSoonCount,
                subtitle: resetSoonCount > 0
                    ? String(localized: "usage.kpi.reset_soon.sub")
                    : String(localized: "usage.kpi.reset_soon.empty"),
                tint: resetSoonCount > 0 ? VeilTheme.primaryText : VeilTheme.tertiaryText
            )
            kpiTile(
                filter: .issues,
                title: "usage.kpi.issues.title",
                count: issueCount,
                subtitle: issuesSubtitle,
                tint: issueCount > 0 ? VeilTheme.danger : VeilTheme.tertiaryText
            )
        }
    }

    private func kpiTile(
        filter: UsageKPIFilter,
        title: LocalizedStringKey,
        count: Int,
        subtitle: String?,
        tint: Color
    ) -> some View {
        let isClearAction = filter == .all
        let isSelected = !isClearAction && kpiFilter == filter
        let isDisabled = isClearAction && kpiFilter == .all
        return Button {
            kpiFilter = (isClearAction || isSelected) ? .all : filter
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if isSelected {
                        Text("usage.kpi.filtering")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(VeilTheme.accent)
                            .lineLimit(1)
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: "\(count)")
                        .font(.system(size: 20, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(tint)
                    if let subtitle, !subtitle.isEmpty {
                        Text(verbatim: subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(isSelected ? VeilTheme.accent : VeilTheme.border, lineWidth: isSelected ? 1.5 : 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Control Toolbar

    private func controlToolbar(
        active: [VPProviderInstance],
        activeDrivers: [String],
        activeDriverCounts: [String: Int]
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    segmentedPickers
                    Spacer(minLength: 8)
                    searchAndSort
                }
                VStack(alignment: .leading, spacing: 8) {
                    segmentedPickers
                    searchAndSort
                }
            }

            if activeDrivers.count > 1 {
                Divider()
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        enginePill(
                            title: String(localized: "usage.filter.all \(active.count)"),
                            driver: nil,
                            selected: driverFilter == nil
                        ) {
                            driverFilter = nil
                        }
                        ForEach(activeDrivers, id: \.self) { driver in
                            let count = activeDriverCounts[driver] ?? 0
                            enginePill(
                                title: String(localized: "usage.filter.driver \(VeilLabels.driver(driver)) \(count)"),
                                driver: driver,
                                selected: driverFilter == driver
                            ) {
                                driverFilter = driverFilter == driver ? nil : driver
                            }
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border))
    }

    private var segmentedPickers: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                ForEach(UsageViewMode.allCases) { mode in
                    let selected = viewMode == mode
                    Button {
                        viewMode = mode
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: mode.systemImage)
                                .font(.system(size: 11.5))
                            Text(mode.titleKey)
                                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        }
                        .foregroundStyle(selected ? VeilTheme.primaryText : VeilTheme.secondaryText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(selected ? VeilTheme.surfaceRaised : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(VeilTheme.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.separator))

            HStack(spacing: 2) {
                ForEach(UsageGroupMode.allCases) { mode in
                    let selected = groupMode == mode
                    Button {
                        groupMode = mode
                    } label: {
                        Text(mode.titleKey)
                            .font(.system(size: 12, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? VeilTheme.primaryText : VeilTheme.secondaryText)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(selected ? VeilTheme.surfaceRaised : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(2)
            .background(VeilTheme.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.separator))
        }
    }

    private var searchAndSort: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.tertiaryText)
                TextField("usage.search.placeholder", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .frame(minWidth: 160, maxWidth: 230)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.tertiaryText)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("usage.search.clear"))
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(VeilTheme.background.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))

            Menu {
                Picker("usage.sort.label", selection: Binding(
                    get: { sortOrder },
                    set: { sortOrder = $0 }
                )) {
                    ForEach(UsageSortOrder.allCases) { order in
                        Text(order.titleKey).tag(order)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 11))
                    Text(sortOrder.titleKey)
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(VeilTheme.primaryText)
                .padding(.horizontal, 10)
                .padding(.vertical, 5.5)
                .background(VeilTheme.background.opacity(0.75), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private func enginePill(title: String, driver: String?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let driver {
                    AgentLogo(driver, size: 14).frame(width: 15, height: 15)
                }
                Text(verbatim: title)
                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
                    .monospacedDigit()
            }
            .foregroundStyle(selected ? Color.white : VeilTheme.secondaryText)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(selected ? VeilTheme.accent : VeilTheme.background.opacity(0.65), in: Capsule())
            .overlay {
                if !selected {
                    Capsule().strokeBorder(VeilTheme.separator)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Active Accounts Content

    @ViewBuilder
    private func activeContent(
        filtered: [VPProviderInstance],
        driverCounts: [String: Int],
        activeDriverCounts: [String: Int],
        now: Date
    ) -> some View {
        if filtered.isEmpty {
            VStack(spacing: 8) {
                Text("usage.filter.empty.title")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                Text("usage.filter.empty.subtitle")
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                Button("usage.filter.reset") {
                    kpiFilter = .all
                    driverFilter = nil
                    searchText = ""
                }
                .buttonStyle(SecondaryCapsuleStyle())
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
            .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border))
        } else if groupMode == .flat {
            if viewMode == .card {
                cardGrid(providers: filtered, driverCounts: driverCounts, showDriver: true, now: now)
            } else {
                listContainer(providers: filtered, driverCounts: driverCounts, showDriver: true, showHeader: true, now: now)
            }
        } else {
            let groups = UsageMetrics.grouped(filtered)
            VStack(alignment: .leading, spacing: 18) {
                ForEach(groups, id: \.driver) { group in
                    let isCollapsed = collapsedDrivers.contains(group.driver)
                    VStack(alignment: .leading, spacing: 10) {
                        UsageGroupHeader(
                            driver: group.driver,
                            providers: group.providers,
                            totalCount: activeDriverCounts[group.driver] ?? group.providers.count,
                            records: store.records,
                            now: now,
                            isCollapsed: isCollapsed,
                            connected: host.connection == .connected,
                            onToggleCollapse: {
                                if isCollapsed {
                                    collapsedDrivers.remove(group.driver)
                                } else {
                                    collapsedDrivers.insert(group.driver)
                                }
                            },
                            onRefreshGroup: {
                                store.refreshGroup(driver: group.driver, providers: filtered)
                            }
                        )
                        if !isCollapsed {
                            if viewMode == .card {
                                cardGrid(providers: group.providers, driverCounts: driverCounts, showDriver: false, now: now)
                            } else {
                                listContainer(providers: group.providers, driverCounts: driverCounts, showDriver: false, showHeader: false, now: now)
                            }
                        }
                    }
                }
            }
        }
    }

    private func cardGrid(
        providers: [VPProviderInstance],
        driverCounts: [String: Int],
        showDriver: Bool,
        now: Date
    ) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 310), spacing: 12, alignment: .top)], spacing: 12) {
            ForEach(providers, id: \.id) { provider in
                UsageAccountCard(
                    provider: provider,
                    record: store.records[provider.id],
                    siblingCount: driverCounts[provider.driver] ?? 1,
                    showDriver: showDriver,
                    now: now,
                    isExpanded: expandedCardWindows.contains(provider.id),
                    connected: host.connection == .connected,
                    onToggleExpand: { toggle(&expandedCardWindows, id: provider.id) },
                    onRefresh: { store.refresh(provider: provider) },
                    onSetDefault: { Task { await host.setDefaultProvider(instance: provider.id) } },
                    onManageAgents: { window.go(.agents) }
                )
            }
        }
    }

    private func listContainer(
        providers: [VPProviderInstance],
        driverCounts: [String: Int],
        showDriver: Bool,
        showHeader: Bool,
        now: Date
    ) -> some View {
        VStack(spacing: 0) {
            if showHeader {
                HStack(spacing: 12) {
                    Text("usage.list.col.account")
                        .frame(width: 205, alignment: .leading)
                    Text("usage.list.col.windows")
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("usage.list.col.reset")
                        .frame(width: 112, alignment: .leading)
                    Text("usage.list.col.balance")
                        .frame(width: 100, alignment: .trailing)
                    Text("usage.list.col.actions")
                        .frame(width: 120, alignment: .trailing)
                }
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(VeilTheme.secondaryText)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(VeilTheme.background.opacity(0.6))
                Divider()
            }

            ForEach(Array(providers.enumerated()), id: \.element.id) { index, provider in
                if index > 0 { Divider() }
                UsageAccountListRow(
                    provider: provider,
                    record: store.records[provider.id],
                    siblingCount: driverCounts[provider.driver] ?? 1,
                    showDriver: showDriver,
                    now: now,
                    isExpanded: expandedListRows.contains(provider.id),
                    connected: host.connection == .connected,
                    onToggleExpand: { toggle(&expandedListRows, id: provider.id) },
                    onRefresh: { store.refresh(provider: provider) },
                    onSetDefault: { Task { await host.setDefaultProvider(instance: provider.id) } },
                    onManageAgents: { window.go(.agents) }
                )
            }
        }
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Collapsible Others Section

    private func othersSection(others: [VPProviderInstance], hasActive: Bool) -> some View {
        let expanded = othersExpanded || !hasActive
        return VStack(spacing: 0) {
            Button {
                othersExpanded.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 14)
                    Text("usage.other")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                    Text(verbatim: "\(others.count)")
                        .font(.system(size: 11.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(VeilTheme.secondaryText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(VeilTheme.background.opacity(0.75), in: Capsule())
                    Spacer(minLength: 8)
                    Text(expanded ? "usage.other.hint_open" : "usage.other.hint_closed")
                        .font(.system(size: 12))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                Divider()
                ForEach(Array(others.enumerated()), id: \.element.id) { index, provider in
                    if index > 0 { Divider() }
                    HStack(spacing: 10) {
                        AgentLogo(provider.driver, size: 18).frame(width: 24)
                        Text(verbatim: VeilLabels.instance(provider))
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(VeilTheme.primaryText)
                        Spacer(minLength: 12)
                        Text(verbatim: VeilLabels.dynamic("usage.manual.\(provider.driver)",
                                                          fallback: String(localized: "usage.unsupported")))
                            .font(.system(size: 12))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .multilineTextAlignment(.trailing)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Helpers

    private func orderedDrivers(in providers: [VPProviderInstance]) -> [String] {
        var seen: Set<String> = []
        return providers.compactMap { provider in
            seen.insert(provider.driver).inserted ? provider.driver : nil
        }
    }

    private func toggle(_ set: inout Set<String>, id: String) {
        if !set.insert(id).inserted {
            set.remove(id)
        }
    }
}
