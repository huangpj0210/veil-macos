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
    var sessions = SessionCache()
    var pendingOpenSurfaces: Set<String> = []
    var pendingOpenURLs: [String: String] = [:]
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
        if !closingSurfaces.isEmpty { closingSurfaces.removeAll() }
        if focusAddressSurfaceID != nil { focusAddressSurfaceID = nil }
        openingCount = 0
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
            _ = try? await client.call(.surfacePrewarm, VPEmpty(), as: VPEmpty.self)
        }
        guard let list = try? await client.call(.surfaceList, VPSurfaceListRequest.with {
            $0.threadID = threadID
        }, as: VPSurfaceListResponse.self) else {
            return
        }
        if available != list.kernelAvailable {
            available = list.kernelAvailable
        }
        let next = list.spaces.first ?? VPBrowserSpace()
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
        if space != next {
            space = next
        }
        sessions.prune(keeping: listedIDs.union(pendingOpenSurfaces), client: client)
        onSync(next.pages)
    }

    func openPage(
        threadID: String,
        url: String,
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
        sessions.remove(surfaceID)
        let _: VPEmpty? = await call(.surfaceClose, VPSurfaceCloseRequest.with { $0.surfaceID = surfaceID }, host: host)
        await refresh(threadID: threadID, host: host, onSync: onSync)
    }

    func call<Response: SwiftProtobuf.Message>(
        _ op: VPOperation,
        _ request: some SwiftProtobuf.Message,
        host: HostStore,
        as type: Response.Type = VPEmpty.self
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
    let agentName: String
    let browser: ThreadBrowserStore
    var isActive: Bool = true
    let onClose: () -> Void
    let onRefresh: @MainActor () async -> Void

    @AppStorage(BrowserPreferences.showFullURLKey) private var showFullURL = false
    @State private var address = ""
    @FocusState private var addressFocused: Bool
    @State private var annotating = false
    @State private var dialogPrompt = ""
    @State private var answeredDialogID: Int32?
    @State private var queuedNavigationURL: String?

    private var current: VPBrowserPage? {
        surfaceID.flatMap { browser.page(for: $0) }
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
            Rectangle().fill(VeilTheme.separator).frame(height: 1)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(VeilTheme.background)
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
                Button { navigate(.back) } label: {
                    Image(systemName: "arrow.left").font(.system(size: 12.5)).frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .disabled(current?.canGoBack != true)
                .help(Text("browser.back"))
                .accessibilityLabel(Text("browser.back"))

                Button { navigate(.forward) } label: {
                    Image(systemName: "arrow.right").font(.system(size: 12.5)).frame(width: 28, height: 28).contentShape(Rectangle())
                }
                .disabled(current?.canGoForward != true)
                .help(Text("browser.forward"))
                .accessibilityLabel(Text("browser.forward"))

                Button { navigate(current?.loading == true ? .stop : .reload) } label: {
                    Image(systemName: current?.loading == true ? "xmark" : "arrow.clockwise")
                        .font(.system(size: 12.5))
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .disabled(current == nil)
                .help(Text(current?.loading == true ? "browser.stop" : "browser.reload"))
                .accessibilityLabel(Text(current?.loading == true ? "browser.stop" : "browser.reload"))
            }
            .buttonStyle(HoverHighlightStyle())
            .foregroundStyle(VeilTheme.secondaryText)

            addressBar

            Button {
                annotating.toggle()
            } label: {
                Image(systemName: "viewfinder")
                    .font(.system(size: 12.5))
                    .foregroundStyle(annotating ? VeilTheme.accent : VeilTheme.secondaryText)
                    .frame(width: 28, height: 28)
                    .background(annotating ? VeilTheme.rowSelected : VeilTheme.surface, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(HoverHighlightStyle())
            .disabled(current == nil)
            .help(Text("browser.annotate"))
            .accessibilityLabel(Text("browser.annotate"))

            Menu {
                Button("browser.mention_in_chat") {
                    if let page = current { browser.mention(page, threadID: threadID, host: host, window: window) }
                }
                .disabled(current == nil)
                Divider()
                Button("browser.copy_address") {
                    if let url = current?.url, !url.isEmpty { copy(url) }
                }
                .disabled(current?.url.isEmpty != false)
                Button("browser.open_external") {
                    if let externalURL { NSWorkspace.shared.open(externalURL) }
                }
                .disabled(externalURL == nil)
                Divider()
                Button("browser.close_tab", action: onClose)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 13))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .frame(width: 28, height: 28)
                    .background(VeilTheme.surface, in: Circle())
                    .contentShape(Circle())
            }
            .menuStyle(.button)
            .buttonStyle(HoverHighlightStyle())
            .menuIndicator(.hidden)
            .fixedSize()
            .help(Text("browser.more"))
            .accessibilityLabel(Text("browser.more"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var addressBar: some View {
        let rawURL = current?.url ?? queuedNavigationURL ?? ""
        let showCenteredHost = !addressFocused && !rawURL.isEmpty && rawURL != "about:blank"
        return ZStack {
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
        .frame(height: 30)
        .padding(.horizontal, 12)
        .background(addressFocused ? VeilTheme.surfaceRaised : VeilTheme.surface, in: Capsule())
        .overlay {
            Capsule()
                .strokeBorder(addressFocused ? VeilTheme.accent.opacity(0.6) : VeilTheme.border.opacity(0.45), lineWidth: 1)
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
            SurfaceViewer(session: session, agentName: agentName, active: isActive)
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
