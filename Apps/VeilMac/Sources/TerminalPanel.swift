import AppKit
import Observation
import SwiftProtobuf
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Per-thread host-owned terminal session store shared across unified inspector tabs.
/// Detaching a client stream never terminates the host PTY (WS-06).
@MainActor @Observable
final class ThreadTerminalStore {
    var terminals: [VPTerminalSessionInfo] = []
    var snapshots: [String: TerminalSessionSnapshot] = [:]
    var pendingOpenTerminals: Set<String> = []
    var closingTerminals: Set<String> = []
    var openErrors: [UUID: VPVeilError] = [:]
    private(set) var openingCount = 0

    @ObservationIgnored private var sessions: [String: TerminalSession] = [:]

    func beginOpening() {
        openingCount += 1
    }

    func endOpening() {
        openingCount = max(0, openingCount - 1)
    }

    func info(for terminalID: String) -> VPTerminalSessionInfo? {
        terminals.first { $0.terminalID == terminalID }
    }

    func session(for terminalID: String) -> TerminalSession? {
        sessions[terminalID]
    }

    func reset() {
        for s in sessions.values {
            s.setMetadataHandler(nil)
            s.detach()
        }
        sessions.removeAll()
        terminals.removeAll()
        snapshots.removeAll()
        pendingOpenTerminals.removeAll()
        closingTerminals.removeAll()
        openErrors.removeAll()
        openingCount = 0
    }

    func detachAll() {
        for s in sessions.values {
            s.detach()
        }
    }

    func sync(
        threadID: String,
        host: HostStore,
        onSync: @MainActor ([VPTerminalSessionInfo]) -> Void
    ) async {
        guard let client = host.surfaceClient,
              let resp = try? await client.call(
                  .terminalList,
                  VPTerminalListRequest.with { $0.threadID = threadID },
                  as: VPTerminalListResponse.self
              ) else {
            return
        }
        applyList(resp.terminals, client: client)
        onSync(resp.terminals)
    }

    func openNew(
        threadID: String,
        cwd: String,
        tabID: UUID,
        host: HostStore
    ) async -> VPTerminalSessionInfo? {
        openErrors.removeValue(forKey: tabID)
        guard let client = host.surfaceClient else {
            openErrors[tabID] = VPVeilError(code: VPErrorCode.connectionHostUnreachable)
            return nil
        }
        do {
            let resp: VPTerminalOpenResponse = try await client.call(
                .terminalOpen,
                VPTerminalOpenRequest.with {
                    $0.threadID = threadID
                    if !cwd.isEmpty { $0.cwd = cwd }
                    $0.rows = 30
                    $0.cols = 100
                },
                as: VPTerminalOpenResponse.self
            )
            let info = resp.terminal
            pendingOpenTerminals.insert(info.terminalID)
            if !terminals.contains(where: { $0.terminalID == info.terminalID }) {
                terminals.append(info)
            }
            ensureSession(for: info, client: client)
            return info
        } catch let remote as VPRemoteError {
            openErrors[tabID] = remote.error
            return nil
        } catch {
            openErrors[tabID] = VPVeilError(code: VPErrorCode.connectionClosed)
            return nil
        }
    }

    func close(
        terminalID: String,
        threadID: String,
        host: HostStore,
        onSync: @MainActor ([VPTerminalSessionInfo]) -> Void
    ) async {
        guard closingTerminals.insert(terminalID).inserted else { return }
        defer { closingTerminals.remove(terminalID) }
        pendingOpenTerminals.remove(terminalID)
        if let removed = sessions.removeValue(forKey: terminalID) {
            removed.setMetadataHandler(nil)
            removed.detach()
        }
        snapshots.removeValue(forKey: terminalID)
        terminals.removeAll { $0.terminalID == terminalID }
        guard let client = host.surfaceClient else { return }
        _ = try? await client.call(
            .terminalClose,
            VPTerminalCloseRequest.with { $0.terminalID = terminalID },
            as: VPEmpty.self
        )
        await sync(threadID: threadID, host: host, onSync: onSync)
    }

    func restart(
        terminalID: String,
        threadID: String,
        cwd: String,
        tabID: UUID,
        host: HostStore
    ) async -> VPTerminalSessionInfo? {
        if closingTerminals.insert(terminalID).inserted {
            defer { closingTerminals.remove(terminalID) }
            pendingOpenTerminals.remove(terminalID)
            if let removed = sessions.removeValue(forKey: terminalID) {
                removed.setMetadataHandler(nil)
                removed.detach()
            }
            snapshots.removeValue(forKey: terminalID)
            terminals.removeAll { $0.terminalID == terminalID }
            if let client = host.surfaceClient {
                _ = try? await client.call(
                    .terminalClose,
                    VPTerminalCloseRequest.with { $0.terminalID = terminalID },
                    as: VPEmpty.self
                )
            }
        }
        return await openNew(threadID: threadID, cwd: cwd, tabID: tabID, host: host)
    }

    private func applyList(_ list: [VPTerminalSessionInfo], client: VPClient) {
        let listedIDs = Set(list.map(\.terminalID))
        let nextPending = pendingOpenTerminals.subtracting(listedIDs)
        if nextPending != pendingOpenTerminals {
            pendingOpenTerminals = nextPending
        }

        let keepIDs = listedIDs.union(pendingOpenTerminals)
        terminals = list.filter { !closingTerminals.contains($0.terminalID) }
        for obsoleteID in Array(sessions.keys) where !keepIDs.contains(obsoleteID) || closingTerminals.contains(obsoleteID) {
            let removed = sessions.removeValue(forKey: obsoleteID)
            removed?.setMetadataHandler(nil)
            removed?.detach()
            snapshots.removeValue(forKey: obsoleteID)
        }
        for info in list where !closingTerminals.contains(info.terminalID) {
            ensureSession(for: info, client: client)
        }
    }

    private func ensureSession(for info: VPTerminalSessionInfo, client: VPClient) {
        let session: TerminalSession
        if let existing = sessions[info.terminalID] {
            session = existing
        } else {
            let created = TerminalSession(info: info)
            created.setMetadataHandler { [weak self] snap in
                self?.snapshots[snap.terminalID] = snap
            }
            sessions[info.terminalID] = created
            snapshots[info.terminalID] = created.snapshot()
            session = created
        }
        if !session.snapshot().attached {
            session.attach(client: client)
        }
    }
}

/// Single-session Metal-rendered integrated terminal panel (WS-06, MAC-01, I18N-07).
/// Multiple terminals are managed as top-level tabs in `InspectorTabBar`.
struct TerminalPanel: View {
    @Environment(HostStore.self) private var host

    let thread: VPThreadSummary
    let tabID: UUID
    let terminalID: String?
    let isActive: Bool
    var store: ThreadTerminalStore
    let onRestart: () async -> Void
    let onRetryOpen: () async -> Void
    let onOpenURL: (String) -> Void

    @State private var fontSize: CGFloat = 13
    @State private var focusToken = 0
    @State private var showFind = false
    @State private var findQuery = ""
    @State private var searchMatches: [TerminalSearchMatch] = []
    @State private var currentSearchIndex = -1
    @State private var scrollToMatchToken = 0
    @State private var showPerfHUD = false
    @State private var perfText = ""
    @FocusState private var findFieldFocused: Bool

    private var currentInfo: VPTerminalSessionInfo? {
        terminalID.flatMap { store.info(for: $0) }
    }

    private var currentSnapshot: TerminalSessionSnapshot? {
        terminalID.flatMap { store.snapshots[$0] }
    }

    private var activeDirectory: String? {
        if let dir = currentSnapshot?.currentDirectory, !dir.isEmpty {
            return dir
        }
        if let cwd = currentInfo?.cwd, !cwd.isEmpty {
            return cwd
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Rectangle().fill(VeilTheme.separator).frame(height: 1)
            if showFind {
                findBar
                Rectangle().fill(VeilTheme.separator).frame(height: 1)
            }
            contentArea
        }
        .background(VeilTheme.background)
        .onAppear {
            if isActive { focusToken += 1 }
        }
        .onChange(of: isActive) { _, nowActive in
            if nowActive { focusToken += 1 }
        }
        .onChange(of: terminalID) { _, newID in
            if showFind && !findQuery.isEmpty { recomputeSearch() }
            if newID != nil && isActive { focusToken += 1 }
        }
        .task(id: "\(showPerfHUD)|\(terminalID ?? "")|\(isActive)") {
            guard showPerfHUD, isActive else { return }
            while !Task.isCancelled {
                refreshPerfHUD()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    // MARK: Header

    private var headerBar: some View {
        HStack(spacing: 6) {
            if let dir = activeDirectory {
                Text(verbatim: (dir as NSString).lastPathComponent)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(Text(verbatim: dir))
            }

            Spacer(minLength: 4)

            ChromeButton("magnifyingglass", help: "inspector.terminal.find", active: showFind) {
                toggleFind()
            }
            .disabled(terminalID == nil)

            ChromeButton("eraser", help: "inspector.terminal.clear") {
                if let terminalID {
                    store.session(for: terminalID)?.clearScrollbackAndScreen()
                }
                focusToken += 1
            }
            .disabled(terminalID == nil)

            ChromeButton("gauge.with.dots.needle.67percent", help: "inspector.terminal.perf_hud", active: showPerfHUD) {
                showPerfHUD.toggle()
            }
            .disabled(terminalID == nil)

            Menu {
                Button("inspector.terminal.font.increase") { fontSize = min(26, fontSize + 1) }
                Button("inspector.terminal.font.decrease") { fontSize = max(9, fontSize - 1) }
                Button("inspector.terminal.font.reset") { fontSize = 13 }
                if !thread.workspacePath.isEmpty {
                    Divider()
                    Button("inspector.terminal.open_external") { Finder.openInTerminal(thread.workspacePath) }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(Text("inspector.terminal.more"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    // MARK: Find Bar

    private var findBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5))
                .foregroundStyle(VeilTheme.secondaryText)
            TextField("inspector.terminal.find.placeholder", text: $findQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($findFieldFocused)
                .onChange(of: findQuery) { _, _ in recomputeSearch() }
                .onSubmit { stepSearch(1) }
                .onExitCommand {
                    showFind = false
                    searchMatches = []
                    currentSearchIndex = -1
                    focusToken += 1
                }

            if !findQuery.isEmpty {
                if searchMatches.isEmpty {
                    Text("inspector.terminal.find.none")
                        .font(.system(size: 11))
                        .foregroundStyle(VeilTheme.tertiaryText)
                } else {
                    Text("inspector.terminal.find.count \(currentSearchIndex + 1) \(searchMatches.count)")
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(VeilTheme.secondaryText)
                }
            }

            ChromeButton("chevron.up", help: "inspector.terminal.find.prev") { stepSearch(-1) }
                .disabled(searchMatches.isEmpty)
            ChromeButton("chevron.down", help: "inspector.terminal.find.next") { stepSearch(1) }
                .disabled(searchMatches.isEmpty)
            ChromeButton("xmark", help: "inspector.terminal.find.close") {
                showFind = false
                searchMatches = []
                currentSearchIndex = -1
                focusToken += 1
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(VeilTheme.surface.opacity(0.5))
    }

    // MARK: Canvas & Empty States

    @ViewBuilder
    private var contentArea: some View {
        if let terminalID, let session = store.session(for: terminalID) {
            VStack(spacing: 0) {
                ZStack(alignment: .topTrailing) {
                    MetalTerminalView(
                        session: session,
                        fontSize: fontSize,
                        isActive: isActive,
                        focusToken: focusToken,
                        searchMatches: searchMatches,
                        currentSearchIndex: currentSearchIndex,
                        scrollToMatchToken: scrollToMatchToken,
                        onOpenURL: handleTerminalURL,
                        onFindShortcut: { toggleFind(openOnly: true) },
                        onFontSizeChange: { fontSize = $0 }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if showPerfHUD && !perfText.isEmpty {
                        Text(verbatim: perfText)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(VeilTheme.primaryText)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(VeilTheme.border.opacity(0.6)))
                            .padding(8)
                            .allowsHitTesting(false)
                    }
                }

                if let snap = currentSnapshot, !snap.running {
                    Rectangle().fill(VeilTheme.separator).frame(height: 1)
                    HStack(spacing: 8) {
                        Text("inspector.terminal.exited \(Int(snap.exitCode))")
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                        Spacer()
                        Button("inspector.terminal.restart") {
                            Task {
                                await onRestart()
                                focusToken += 1
                            }
                        }
                        .buttonStyle(SecondaryCapsuleStyle())
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(VeilTheme.surface.opacity(0.65))
                }
            }
        } else if let error = store.openErrors[tabID] {
            ContentUnavailableView {
                Label("inspector.terminal.error.title", systemImage: "terminal")
            } description: {
                Text(verbatim: ErrorText.describe(error))
            } actions: {
                Button("host.retry") {
                    Task {
                        await onRetryOpen()
                        focusToken += 1
                    }
                }
                .buttonStyle(SecondaryCapsuleStyle())
                if !thread.workspacePath.isEmpty {
                    Button("inspector.terminal.open_external") { Finder.openInTerminal(thread.workspacePath) }
                        .buttonStyle(SecondaryCapsuleStyle())
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(18)
        } else {
            VStack(spacing: 10) {
                ProgressView()
                Text("inspector.terminal.starting")
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.secondaryText)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Actions

    private func toggleFind(openOnly: Bool = false) {
        if showFind && !openOnly {
            showFind = false
            searchMatches = []
            currentSearchIndex = -1
            focusToken += 1
        } else {
            showFind = true
            findFieldFocused = true
            if !findQuery.isEmpty { recomputeSearch() }
        }
    }

    private func recomputeSearch() {
        guard let terminalID, let session = store.session(for: terminalID), !findQuery.isEmpty else {
            searchMatches = []
            currentSearchIndex = -1
            return
        }
        let matches = session.withEmulator { $0.activeGrid.search(findQuery) }
        searchMatches = matches
        if matches.isEmpty {
            currentSearchIndex = -1
        } else {
            currentSearchIndex = matches.count - 1
            scrollToMatchToken += 1
        }
    }

    private func stepSearch(_ delta: Int) {
        guard !searchMatches.isEmpty else { return }
        let count = searchMatches.count
        currentSearchIndex = ((currentSearchIndex + delta) % count + count) % count
        scrollToMatchToken += 1
    }

    private func refreshPerfHUD() {
        guard let terminalID, let session = store.session(for: terminalID) else {
            perfText = ""
            return
        }
        let t = session.telemetry()
        let fpsText = t.fps > 0 ? String(format: "%.0f fps", t.fps) : "idle"
        let frameText = String(format: "%.2f ms", t.frameMs)
        let bwText = t.throughputMBps > 0.01 ? String(format: "%.1f MB/s", t.throughputMBps) : "0 MB/s"
        perfText = "\(t.cols)×\(t.rows) · \(fpsText) · \(frameText) · \(bwText) · +\(t.scrollback)L"
    }

    private func handleTerminalURL(_ raw: String) {
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            onOpenURL(raw)
        } else if let url = URL(string: raw) {
            NSWorkspace.shared.open(url)
        }
    }
}
