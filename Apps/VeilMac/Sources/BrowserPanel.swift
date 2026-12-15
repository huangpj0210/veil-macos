import AppKit
import Observation
import SwiftProtobuf
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Per-thread browser session & surface state shared between the unified
/// inspector tab bar and individual single-page `BrowserPanel` instances.
@MainActor @Observable
final class ThreadBrowserStore {
    var space = VPBrowserSpace()
    var available = true
    var profiles: [String] = ["default"]
    var sessions = SessionCache()
    var pendingOpenSurfaces: Set<String> = []
    var pendingOpenURLs: [String: String] = [:]
    var pendingOpenIncognito: Set<String> = []
    var closingSurfaces: Set<String> = []
    var focusAddressSurfaceID: String?
    private(set) var openingCount = 0
    @ObservationIgnored var lastViewportSize: CGSize = .zero
    @ObservationIgnored private var prewarmRequested = false

    func beginOpening() {
        openingCount += 1
    }

    func endOpening() {
        openingCount = max(0, openingCount - 1)
    }

    func reset() {
        if space != VPBrowserSpace() { space = VPBrowserSpace() }
        if !available { available = true }
        if !pendingOpenSurfaces.isEmpty { pendingOpenSurfaces.removeAll() }
        if !pendingOpenURLs.isEmpty { pendingOpenURLs.removeAll() }
        if !pendingOpenIncognito.isEmpty { pendingOpenIncognito.removeAll() }
        if !closingSurfaces.isEmpty { closingSurfaces.removeAll() }
        if focusAddressSurfaceID != nil { focusAddressSurfaceID = nil }
        openingCount = 0
        prewarmRequested = false
        sessions.stopAll()
    }

    func page(for surfaceID: String) -> VPBrowserPage? {
        space.pages.first { $0.surfaceID == surfaceID }
    }

    func recordingState(for surfaceID: String) -> (recording: Bool, startedAtMs: Int64) {
        if let liveSession = sessions.existingSession(for: surfaceID),
           !liveSession.ended,
           (liveSession.isRecording || liveSession.page.surfaceID == surfaceID) {
            return (liveSession.isRecording, liveSession.recordingStartedAtMs)
        }
        if let listed = page(for: surfaceID) {
            return (listed.recording, listed.recordingStartedAtMs)
        }
        return (false, 0)
    }

    func session(for surfaceID: String, client: VPClient) -> SurfaceSession {
        sessions.session(for: surfaceID, client: client)
    }

    func stopAll() {
        sessions.stopAll()
    }

    func poll(threadID: String, host: HostStore, onSync: @MainActor ([VPBrowserPage]) -> Void) async {
        while !Task.isCancelled {
            await refresh(threadID: threadID, host: host, onSync: onSync)
            let activeWork = !space.pages.isEmpty
                || !pendingOpenSurfaces.isEmpty
                || openingCount > 0
                || space.controller == .agent
            try? await Task.sleep(for: activeWork ? .seconds(1) : .seconds(3))
        }
    }

    func refresh(threadID: String, host: HostStore, onSync: @MainActor ([VPBrowserPage]) -> Void) async {
        guard let client = host.surfaceClient else { return }
        if !prewarmRequested {
            prewarmRequested = true
            Task {
                do {
                    _ = try await client.call(.surfacePrewarm, VPEmpty(), as: VPEmpty.self)
                } catch let error as VPRemoteError {
                    if error.error.code != "browser.not_installed" {
                        await MainActor.run { self.prewarmRequested = false }
                    }
                } catch {
                    await MainActor.run { self.prewarmRequested = false }
                }
            }
        }
        guard let list = try? await client.call(.surfaceList, VPSurfaceListRequest.with {
            $0.threadID = threadID
        }, as: VPSurfaceListResponse.self) else {
            return
        }
        if available != list.kernelAvailable {
            available = list.kernelAvailable
        }
        if !list.profiles.isEmpty, profiles != list.profiles {
            profiles = list.profiles
        }
        let next = list.spaces.first ?? VPBrowserSpace()
        applySpace(next, client: client)
        onSync(next.pages)
    }

    func applySpace(_ next: VPBrowserSpace, client: VPClient?) {
        let listedIDs = Set(next.pages.map(\.surfaceID))
        let nextPending = pendingOpenSurfaces.subtracting(listedIDs)
        if nextPending != pendingOpenSurfaces {
            pendingOpenSurfaces = nextPending
        }
        if !pendingOpenURLs.isEmpty {
            var nextURLs = pendingOpenURLs
            for id in listedIDs {
                nextURLs.removeValue(forKey: id)
            }
            if nextURLs != pendingOpenURLs {
                pendingOpenURLs = nextURLs
            }
        }
        let nextIncognito = pendingOpenIncognito.subtracting(listedIDs)
        if nextIncognito != pendingOpenIncognito {
            pendingOpenIncognito = nextIncognito
        }
        if space != next {
            space = next
        }
        if let client {
            sessions.prune(keeping: listedIDs.union(pendingOpenSurfaces), client: client)
        }
    }

    func openPage(
        threadID: String,
        url: String,
        incognito: Bool = false,
        profile: String = "default",
        viewportSize: CGSize,
        displayScale: CGFloat,
        host: HostStore
    ) async -> String? {
        guard let client = host.surfaceClient else { return nil }
        let opened: VPSurfaceOpenResponse
        do {
            opened = try await client.call(
                .surfaceOpen,
                VPSurfaceOpenRequest.with {
                    $0.threadID = threadID
                    $0.url = url
                    $0.incognito = incognito
                    if !incognito, !profile.isEmpty, profile != "default" {
                        $0.profile = profile
                    }
                    if viewportSize.width > 0, viewportSize.height > 0 {
                        $0.width = UInt32(min(3840, max(320, viewportSize.width.rounded())))
                        $0.height = UInt32(min(2400, max(240, viewportSize.height.rounded())))
                        $0.scale = min(max(displayScale, 1), 3)
                    }
                },
                as: VPSurfaceOpenResponse.self
            )
        } catch let error as VPRemoteError {
            if error.error.code == "browser.not_installed" {
                available = false
            } else {
                host.presentedError = error.error
            }
            return nil
        } catch {
            return nil
        }

        pendingOpenSurfaces.insert(opened.surfaceID)
        pendingOpenURLs[opened.surfaceID] = url
        if incognito {
            pendingOpenIncognito.insert(opened.surfaceID)
        }
        if url == "about:blank" {
            focusAddressSurfaceID = opened.surfaceID
        }
        return opened.surfaceID
    }

    func closePage(
        surfaceID: String,
        threadID: String,
        host: HostStore,
        onSync: @MainActor ([VPBrowserPage]) -> Void
    ) async {
        guard closingSurfaces.insert(surfaceID).inserted else { return }
        defer { closingSurfaces.remove(surfaceID) }
        pendingOpenSurfaces.remove(surfaceID)
        pendingOpenURLs.removeValue(forKey: surfaceID)
        pendingOpenIncognito.remove(surfaceID)
        sessions.remove(surfaceID)
        let _: VPEmpty? = await call(.surfaceClose, VPSurfaceCloseRequest.with { $0.surfaceID = surfaceID }, host: host)
        await refresh(threadID: threadID, host: host, onSync: onSync)
    }

    func call<Request, Response>(
        _ op: VPOp<Request, Response>,
        _ request: Request,
        host: HostStore,
        as type: Response.Type = Response.self
    ) async -> Response? {
        guard let client = host.surfaceClient else { return nil }
        do {
            return try await client.call(op, request, as: type)
        } catch let error as VPRemoteError {
            host.presentedError = error.error
        } catch {}
        return nil
    }

    func mention(_ page: VPBrowserPage, threadID: String, host: HostStore, window: WindowModel) {
        let draft = host.draft(for: threadID)
        if !draft.browserPageRefs.contains(where: { $0.surfaceID == page.surfaceID }) {
            draft.browserPageRefs.append(DraftBrowserPageRef(
                surfaceID: page.surfaceID,
                label: page.label,
                title: page.title,
                url: page.url
            ))
        }
        window.revealConversation()
        window.focusComposer()
    }
}

/// Single-page browser view hosted inside a tab of `InspectorPanel` (SRF-06, BRW-01).
/// Page tabs themselves live in the unified `InspectorTabBar`.
struct BrowserPanel: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let threadID: String
    let surfaceID: String?
    var openingURL: String? = nil
    var openingIncognito: Bool = false
    let agentName: String
    let browser: ThreadBrowserStore
    var isActive: Bool = true
    let onClose: () -> Void
    var onDetach: (() -> Void)? = nil
    var onOpenIncognito: ((String) -> Void)? = nil
    var onOpenWithProfile: ((String, String) -> Void)? = nil
    let onRefresh: @MainActor () async -> Void

    @AppStorage(BrowserPreferences.showFullURLKey) private var showFullURL = false
    @AppStorage(BrowserPreferences.showEdgeGlowKey) private var showEdgeGlow = true
    @AppStorage(BrowserPreferences.showAgentCursorKey) private var showAgentCursor = true
    @AppStorage(BrowserPreferences.selectedProfileKey) private var selectedProfile = "default"
    @State private var address = ""
    @FocusState private var addressFocused: Bool
    @State private var annotating = false
    @State private var capture: SurfaceCapture?
    @State private var capturing = false
    @State private var dialogPrompt = ""
    @State private var answeredDialogID: Int32?
    @State private var queuedNavigationURL: String?
    @State private var showFindBar = false
    @State private var findQuery = ""
    @State private var findMatchCase = false
    @State private var showEmulationPopover = false
    @State private var showNewProfileSheet = false
    @State private var showDevTools = false
    @State private var currentZoom: Double = 0

    private var current: VPBrowserPage? {
        surfaceID.flatMap { browser.page(for: $0) }
    }

    private var isIncognito: Bool {
        current?.incognito ?? surfaceID.map { browser.pendingOpenIncognito.contains($0) } ?? openingIncognito
    }

    private var effectiveURL: String {
        current?.url ?? surfaceID.flatMap { browser.pendingOpenURLs[$0] } ?? openingURL ?? ""
    }

    private var externalURL: URL? {
        guard let raw = current?.url, let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            controlBar
            if showFindBar {
                BrowserFindBar(
                    query: $findQuery,
                    matchCase: $findMatchCase,
                    onFind: { forward in performFind(forward: forward, findNext: !findQuery.isEmpty) },
                    onClose: { closeFindBar() }
                )
            }
            Rectangle().fill(VeilTheme.separator).frame(height: 1)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if showDevTools, let surfaceID {
                BrowserDevToolsDrawer(surfaceID: surfaceID, isActive: isActive)
            }
        }
        .background(VeilTheme.background)
        .background {
            if isActive && current != nil {
                BrowserShortcutLayer(
                    onFind: { showFindBar = true },
                    onZoomIn: { adjustZoom(delta: 0.5) },
                    onZoomOut: { adjustZoom(delta: -0.5) },
                    onZoomReset: { resetZoom() }
                )
            }
        }
        .sheet(item: $capture) { SurfaceCaptureSheet(capture: $0) }
        .sheet(isPresented: $showNewProfileSheet) {
            BrowserNewProfileSheet { name in
                selectedProfile = name
                if !browser.profiles.contains(name) {
                    browser.profiles.append(name)
                }
                onOpenWithProfile?(externalURL?.absoluteString ?? "about:blank", name)
            }
        }
        .task(id: surfaceID) {
            annotating = false
            dialogPrompt = current?.dialog.defaultPrompt ?? ""
            answeredDialogID = nil
            if let queued = queuedNavigationURL, let surfaceID {
                queuedNavigationURL = nil
                address = Self.editableAddress(for: queued)
                await navigateURL(queued, on: surfaceID)
            } else {
                address = Self.editableAddress(for: effectiveURL)
            }
            if isActive {
                if surfaceID == nil, openingURL == "about:blank" {
                    addressFocused = true
                } else if let surfaceID, browser.focusAddressSurfaceID == surfaceID {
                    browser.focusAddressSurfaceID = nil
                    addressFocused = true
                }
            }
        }
        .onChange(of: isActive) { _, nowActive in
            if !nowActive {
                addressFocused = false
                annotating = false
            } else if surfaceID == nil, openingURL == "about:blank" {
                addressFocused = true
            } else if let surfaceID, browser.focusAddressSurfaceID == surfaceID {
                browser.focusAddressSurfaceID = nil
                addressFocused = true
            }
        }
        .onChange(of: browser.focusAddressSurfaceID) { _, requested in
            if isActive, let surfaceID, requested == surfaceID {
                browser.focusAddressSurfaceID = nil
                addressFocused = true
            }
        }
        .onChange(of: current?.dialog.id) {
            dialogPrompt = current?.dialog.defaultPrompt ?? ""
            answeredDialogID = nil
        }
        .onChange(of: current?.url) {
            if !addressFocused {
                address = Self.editableAddress(for: effectiveURL)
            }
        }
        .onChange(of: addressFocused) { _, focused in
            if !focused {
                address = Self.editableAddress(for: queuedNavigationURL ?? effectiveURL)
            }
        }
    }

    // MARK: Pieces

    private var toolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                RoundToolbarButton(icon: "arrow.left", help: "browser.back") { navigate(.back) }
                    .disabled(current?.canGoBack != true)
                RoundToolbarButton(icon: "arrow.right", help: "browser.forward") { navigate(.forward) }
                    .disabled(current?.canGoForward != true)
                let loading = current?.loading == true
                RoundToolbarButton(icon: loading ? "xmark" : "arrow.clockwise", help: loading ? "browser.stop" : "browser.reload") {
                    navigate(loading ? .stop : .reload)
                }
                .disabled(current == nil)
            }

            addressBar

            HStack(spacing: 4) {
                RoundToolbarButton(icon: "at", help: "browser.mention_in_chat", filled: true, action: mentionCurrentPage)
                    .accessibilityIdentifier("browser.mention")
                if let onDetach {
                    RoundToolbarButton(icon: "rectangle.portrait.and.arrow.right", help: "surface.window.detach", filled: true, action: onDetach)
                        .accessibilityIdentifier("browser.detach")
                }
                RoundToolbarButton(icon: "viewfinder", help: annotating ? "browser.annotate.exit" : "browser.annotate",
                                   filled: true, selected: annotating) {
                    annotating.toggle()
                }
                RoundToolbarButton(icon: "slider.horizontal.3", help: "browser.emulation.title",
                                   filled: true, selected: showEmulationPopover) {
                    showEmulationPopover.toggle()
                }
                .popover(isPresented: $showEmulationPopover, arrowEdge: .bottom) {
                    if let page = current {
                        BrowserViewportEmulationPopover(page: page) { req in
                            Task { await applyConfigure(req) }
                        }
                    }
                }
                RoundToolbarButton(icon: "ant", help: "browser.devtools.toggle",
                                   filled: true, selected: showDevTools) {
                    showDevTools.toggle()
                }
            }
            .disabled(current == nil || !isActive)

            Menu {
                Button("capture.title") {
                    guard let surfaceID else { return }
                    capturing = true
                    Task {
                        defer { capturing = false }
                        let result: VPSurfaceSnapshotResponse? = await host.call(
                            .surfaceSnapshot, VPSurfaceSnapshotRequest.with { $0.surfaceID = surfaceID }
                        )
                        guard let result else { return }
                        capture = SurfaceCapture(threadID: threadID, png: result.png)
                    }
                }.disabled(current == nil || capturing || !isActive)
                Button("browser.mention_in_chat", action: mentionCurrentPage)
                    .disabled(current == nil)
                Button("browser.find.menu") {
                    showFindBar = true
                }
                .disabled(current == nil)
                Divider()
                Menu("browser.zoom.menu") {
                    Button("browser.zoom.in") { adjustZoom(delta: 0.5) }
                    Button("browser.zoom.out") { adjustZoom(delta: -0.5) }
                    Button("browser.zoom.reset") { resetZoom() }
                }
                .disabled(current == nil)
                if let onOpenWithProfile {
                    Menu("browser.profile.menu") {
                        let profiles = browser.profiles.isEmpty ? ["default"] : browser.profiles
                        ForEach(profiles, id: \.self) { profile in
                            Button {
                                selectedProfile = profile
                                onOpenWithProfile("about:blank", profile)
                            } label: {
                                let label = profile == "default" ? String(localized: "browser.profile.default") : profile
                                if (current?.profile.isEmpty != false ? "default" : current?.profile) == profile {
                                    Label(label, systemImage: "checkmark")
                                } else {
                                    Text(verbatim: label)
                                }
                            }
                        }
                        Divider()
                        Button("browser.profile.new.button") {
                            showNewProfileSheet = true
                        }
                    }
                }
                Divider()
                Button("browser.copy_address") {
                    if let url = current?.url, !url.isEmpty { copy(url) }
                }
                .disabled(current?.url.isEmpty != false)
                Button("browser.open_external") {
                    if let externalURL { SafeExternalOpen.open(externalURL) }
                }
                .disabled(externalURL == nil)
                if host.isConnected, let onOpenIncognito {
                    Divider()
                    Button("browser.open_new_incognito") {
                        onOpenIncognito("about:blank")
                    }
                    if !isIncognito, let externalURL {
                        Button("browser.reopen_incognito") {
                            onOpenIncognito(externalURL.absoluteString)
                        }
                    }
                }
                Divider()
                Button("browser.close_tab", action: onClose)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13))
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .menuStyle(.button)
            .buttonStyle(RoundToolbarButtonStyle(filled: true))
            .menuIndicator(.hidden)
            .fixedSize()
            .help(Text("browser.more"))
            .accessibilityLabel(Text("browser.more"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func mentionCurrentPage() {
        guard let page = current else { return }
        browser.mention(page, threadID: threadID, host: host, window: window)
    }

    private var addressBar: some View {
        let rawURL = current?.url ?? queuedNavigationURL ?? ""
        let showCenteredHost = !addressFocused && !rawURL.isEmpty && rawURL != "about:blank"
        return HStack(spacing: 6) {
            if isIncognito {
                let icon = Image(systemName: "eye.slash").font(.system(size: 10.5, weight: .medium))
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) {
                        icon
                        Text("browser.incognito").font(.system(size: 11, weight: .medium))
                    }
                    .fixedSize()
                    icon
                }
                .foregroundStyle(VeilTheme.secondaryText)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(VeilTheme.rowSelected, in: Capsule())
                .help(Text("browser.incognito.tooltip"))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("browser.incognito"))
            }

            ZStack {
                TextField(text: $address, prompt: Text("browser.address")) { EmptyView() }
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .foregroundStyle(VeilTheme.primaryText)
                    .focused($addressFocused)
                    .onSubmit { go() }
                    .onExitCommand { addressFocused = false }
                    .opacity(showCenteredHost ? 0.001 : 1)

                if showCenteredHost {
                    Text(verbatim: showFullURL ? rawURL : Self.displayHost(for: rawURL))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: showFullURL ? .leading : .center)
                        .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 30)
        .padding(.leading, isIncognito ? 6 : 12)
        .padding(.trailing, 12)
        .background(addressFocused ? VeilTheme.surfaceRaised : VeilTheme.surface, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(
                    addressFocused
                        ? VeilTheme.accent.opacity(0.6)
                        : (isIncognito ? VeilTheme.secondaryText.opacity(0.35) : VeilTheme.border.opacity(0.45)),
                    lineWidth: 1
                )
        }
        .contentShape(Capsule())
        .onTapGesture {
            if !addressFocused {
                address = Self.editableAddress(for: queuedNavigationURL ?? effectiveURL)
                addressFocused = true
            }
        }
    }

    /// Who controls the space and what a person can do about it (§5.5).
    @ViewBuilder private var controlBar: some View {
        let space = browser.space
        let overridePage = current.flatMap { $0.viewportOverrideWidth > 0 && $0.viewportOverrideHeight > 0 ? $0 : nil }
        if !space.threadID.isEmpty, showsEndedBanner || (!space.ended && showsControlBanner) || overridePage != nil {
            HStack(spacing: 8) {
                if showsEndedBanner {
                    Text("browser.task_ended")
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if let overridePage { viewportBadge(for: overridePage) }
                    Button("browser.return") { Task { await control(.return) } }
                        .buttonStyle(SecondaryCapsuleStyle())
                } else if space.ended {
                    if let overridePage {
                        viewportBadge(for: overridePage)
                        Spacer(minLength: 0)
                    }
                } else {
                    switch space.controller {
                    case .agent:
                        HStack(spacing: 6) {
                            AgentActivityPulseDot(size: 10, animated: !reduceMotion)
                            Text("browser.controlled_by \(agentName)")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(VeilTheme.accent)
                                .lineLimit(1)
                                .modifier(LiveShimmer(active: !reduceMotion, tint: Color.white.opacity(0.5)))
                        }
                        Spacer(minLength: 0)
                        if let overridePage { viewportBadge(for: overridePage) }
                        Button("browser.takeover") { Task { await control(.takeover) } }
                            .buttonStyle(SecondaryCapsuleStyle())
                    case .human where space.hold != .implicit:
                        Text(space.hold == .handoff ? "browser.handoff" : "browser.you_control")
                            .font(.system(size: 11.5))
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if let overridePage { viewportBadge(for: overridePage) }
                        if space.hold == .handoff {
                            Button("browser.handoff_return") { Task { await control(.return) } }
                                .buttonStyle(PrimaryCapsuleStyle())
                        } else {
                            Button("browser.return") { Task { await control(.return) } }
                                .buttonStyle(SecondaryCapsuleStyle())
                        }
                        Button("browser.end") { Task { await control(.end) } }
                            .buttonStyle(SecondaryCapsuleStyle())
                    default:
                        if let overridePage {
                            viewportBadge(for: overridePage)
                            Spacer(minLength: 0)
                        } else if space.waitingHandback {
                            Spacer(minLength: 0)
                        }
                        if space.waitingHandback {
                            Button("browser.continue") { Task { await control(.return) } }
                                .buttonStyle(SecondaryCapsuleStyle())
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(VeilTheme.surface.opacity(0.6))
        }
    }

    private func viewportBadge(for page: VPBrowserPage) -> some View {
        BrowserViewportBadge(width: page.viewportOverrideWidth, height: page.viewportOverrideHeight) {
            Task {
                let _: VPEmpty? = await browser.call(.surfaceConfigure, VPSurfaceConfigureRequest.with {
                    $0.surfaceID = page.surfaceID
                    $0.width = 0
                    $0.height = 0
                    $0.scale = 0
                    $0.zoom = 0
                }, host: host)
                await onRefresh()
            }
        }
    }

    private var threadIsRunning: Bool {
        guard let status = host.shell.threads[threadID]?.status else { return false }
        return [.running, .waitingApproval, .waitingAnswer, .waitingGate].contains(status)
    }

    private var showsEndedBanner: Bool {
        browser.space.ended && browser.space.endedBy == "user" && threadIsRunning
    }

    private var showsControlBanner: Bool {
        switch browser.space.controller {
        case .agent:
            return true
        case .human where browser.space.hold != .implicit:
            return true
        default:
            return browser.space.waitingHandback
        }
    }

    @ViewBuilder private var content: some View {
        if !browser.available {
            ContentUnavailableView {
                Label("browser.unavailable.title", systemImage: "globe")
            } description: {
                Text("browser.unavailable.message")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let surfaceID, let client = host.surfaceClient {
            let session = browser.session(for: surfaceID, client: client)
            SurfaceViewer(
                session: session,
                agentName: agentName,
                active: isActive,
                showEdgeGlow: showEdgeGlow,
                showAgentCursor: showAgentCursor
            )
                .id(surfaceID)
                .overlay {
                    if current == nil && browser.pendingOpenSurfaces.contains(surfaceID) && session.displayRect == .zero {
                        ProgressView()
                            .allowsHitTesting(false)
                    }
                }
                .overlay {
                    if annotating, let page = current {
                        BrowserAnnotationOverlay(
                            threadID: threadID,
                            page: page,
                            session: session,
                            active: $annotating
                        )
                    }
                }
                .alert(
                    Text(verbatim: current?.dialog.message ?? ""),
                    isPresented: Binding(
                        get: {
                            guard isActive, let page = current else { return false }
                            return page.hasDialog && answeredDialogID != page.dialog.id
                        },
                        set: { presented in
                            if !presented, let page = current, page.hasDialog, answeredDialogID != page.dialog.id {
                                answer(page, accept: false)
                            }
                        }
                    )
                ) {
                    if let page = current {
                        if page.dialog.type == "prompt" {
                            TextField("browser.dialog.prompt", text: $dialogPrompt)
                        }
                        Button("browser.dialog.ok") {
                            answer(page, accept: true, text: page.dialog.type == "prompt" ? dialogPrompt : "")
                        }
                        if page.dialog.type != "alert" {
                            Button("browser.dialog.cancel", role: .cancel) { answer(page, accept: false) }
                        }
                    }
                }
        } else if surfaceID == nil || surfaceID.map({ browser.pendingOpenSurfaces.contains($0) }) == true {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ContentUnavailableView {
                Label("browser.empty.title", systemImage: "globe")
            } description: {
                Text("browser.empty.message")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: Helpers

    static func displayHost(for rawURL: String) -> String {
        guard let url = URL(string: rawURL), let host = url.host, !host.isEmpty else {
            return rawURL
        }
        if let port = url.port {
            return "\(host):\(port)"
        }
        return host
    }

    private static func editableAddress(for rawURL: String) -> String {
        rawURL == "about:blank" ? "" : rawURL
    }

    // MARK: Actions

    private func go() {
        addressFocused = false
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let target = InspectorURLParser.normalize(trimmed) ?? trimmed
        guard let surfaceID else {
            queuedNavigationURL = target
            return
        }
        Task {
            await navigateURL(target, on: surfaceID)
        }
    }

    private func navigateURL(_ target: String, on surfaceID: String) async {
        let _: VPEmpty? = await browser.call(
            .surfaceNavigate,
            VPSurfaceNavigateRequest.with {
                $0.surfaceID = surfaceID
                $0.action = .url
                $0.url = target
            },
            host: host
        )
    }

    private func navigate(_ action: VPNavigateAction) {
        guard let surfaceID else { return }
        Task {
            let _: VPEmpty? = await browser.call(
                .surfaceNavigate,
                VPSurfaceNavigateRequest.with {
                    $0.surfaceID = surfaceID
                    $0.action = action
                },
                host: host
            )
        }
    }

    private func control(_ action: VPControlAction) async {
        guard let surfaceID else { return }
        let _: VPEmpty? = await browser.call(.surfaceControl, VPSurfaceControlRequest.with {
            $0.threadID = threadID
            $0.action = action
            $0.surfaceID = surfaceID
        }, host: host)
        await onRefresh()
    }

    private func answer(_ page: VPBrowserPage, accept: Bool, text: String = "") {
        let dialogID = page.dialog.id
        answeredDialogID = dialogID
        Task {
            let response: VPEmpty? = await browser.call(.surfaceDialog, VPSurfaceDialogRequest.with {
                $0.surfaceID = page.surfaceID
                $0.dialogID = dialogID
                $0.accept = accept
                $0.text = text
            }, host: host)
            if response == nil, answeredDialogID == dialogID {
                answeredDialogID = nil
            }
            await onRefresh()
        }
    }

    private func performFind(forward: Bool, findNext: Bool) {
        guard let surfaceID else { return }
        let query = findQuery
        let matchCase = findMatchCase
        Task {
            let _: VPEmpty? = await browser.call(.surfaceFind, VPSurfaceFindRequest.with {
                $0.surfaceID = surfaceID
                $0.query = query
                $0.forward = forward
                $0.matchCase = matchCase
                $0.findNext = findNext
            }, host: host)
        }
    }

    private func closeFindBar() {
        showFindBar = false
        findQuery = ""
        performFind(forward: true, findNext: false)
    }

    private func adjustZoom(delta: Double) {
        guard let surfaceID else { return }
        currentZoom = min(4, max(-3, currentZoom + delta))
        let nextZoom = currentZoom
        Task {
            await applyConfigure(VPSurfaceConfigureRequest.with {
                $0.surfaceID = surfaceID
                $0.zoom = nextZoom
                $0.hasZoom_p = true
            })
        }
    }

    private func resetZoom() {
        guard let surfaceID else { return }
        currentZoom = 0
        Task {
            await applyConfigure(VPSurfaceConfigureRequest.with {
                $0.surfaceID = surfaceID
                $0.zoom = 0
                $0.hasZoom_p = true
            })
        }
    }

    private func applyConfigure(_ request: VPSurfaceConfigureRequest) async {
        let _: VPEmpty? = await browser.call(.surfaceConfigure, request, host: host)
        await onRefresh()
    }
}

/// One viewer session per page, kept across re-renders so its streams survive.
@MainActor final class SessionCache {
    private struct Entry {
        let clientID: ObjectIdentifier
        let session: SurfaceSession
    }

    private var sessions: [String: Entry] = [:]

    func existingSession(for surface: String) -> SurfaceSession? {
        sessions[surface]?.session
    }

    func session(for surface: String, client: VPClient) -> SurfaceSession {
        let clientID = ObjectIdentifier(client)
        if let existing = sessions[surface], existing.clientID == clientID {
            return existing.session
        }
        sessions.removeValue(forKey: surface)?.session.stop()
        let created = SurfaceSession(client: client, surfaceID: surface)
        sessions[surface] = Entry(clientID: clientID, session: created)
        return created
    }

    func remove(_ surface: String) {
        sessions.removeValue(forKey: surface)?.session.stop()
    }

    func prune(keeping validSurfaces: Set<String>, client: VPClient) {
        let clientID = ObjectIdentifier(client)
        for (id, entry) in sessions where !validSurfaces.contains(id) || entry.clientID != clientID {
            entry.session.stop()
            sessions.removeValue(forKey: id)
        }
    }

    func stopAll() {
        for entry in sessions.values {
            entry.session.stop()
        }
        sessions.removeAll()
    }
}
