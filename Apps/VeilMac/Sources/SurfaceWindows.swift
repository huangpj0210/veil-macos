import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

/// SRF-06. A window owns a viewer, never the underlying page, emulator or
/// control grant. The docked viewer stands down until the panel closes.
@MainActor @Observable
final class SurfaceWindows: NSObject, NSWindowDelegate {
    enum Target: Hashable {
        case browser(String, String)
        case device(String, String)

        var thread: String {
            switch self {
            case let .browser(id, _), let .device(id, _): id
            }
        }
    }

    private var panels = [Target: NSPanel]()
    @ObservationIgnored private var automatic = [String: Target]()

    func contains(_ target: Target) -> Bool { panels[target] != nil }
    func close(_ target: Target) { panels[target]?.close() }
    func show(_ target: Target) { panels[target]?.orderFront(nil) }

    func discard(_ threadIDs: Set<String>) {
        for target in Array(panels.keys) where threadIDs.contains(target.thread) { close(target) }
    }

    func finishPresentation(_ threadID: String) {
        if let target = automatic.removeValue(forKey: threadID) { close(target) }
    }

    func browser(_ page: String, space: VPBrowserSpace, thread: VPThreadSummary,
                 host: HostStore, owner: WindowModel, requested: Bool = false) {
        let target = Target.browser(thread.id, page)
        if requested, automatic[thread.id] != target { finishPresentation(thread.id) }
        if contains(target) {
            if !requested { automatic.removeValue(forKey: thread.id) }
            show(target)
            return
        }
        guard space.pages.contains(where: { $0.surfaceID == page }) else { return }
        if requested { automatic[thread.id] = target }
        present(target, title: String(localized: "inspector.tab.browser"), size: CGSize(width: 820, height: 630),
                host: host, owner: owner) { visible in
            FloatingBrowser(thread: thread, pageID: page, space: space, visible: visible)
        }
    }

    func device(_ device: VPMobileDevice, threadID: String, host: HostStore, owner: WindowModel) {
        let target = Target.device(threadID, device.id)
        if contains(target) { show(target); return }
        let viewer = UUID().uuidString
        present(target, title: HiddenControlVisuals.visualize(device.name), size: CGSize(width: 430, height: 700),
                host: host, owner: owner) { visible in
            MobileViewer(threadID: threadID, device: device, viewer: viewer, isActive: visible)
        }
    }

    private func present<Content: View>(_ target: Target, title: String, size: CGSize,
                                        host: HostStore, owner: WindowModel,
                                        @ViewBuilder content: @escaping (Bool) -> Content) {
        let panel = NSPanel(contentRect: .init(origin: .zero, size: size),
                            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.title = title
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.level = .floating
        panel.collectionBehavior = [.fullScreenAuxiliary]
        panel.isRestorable = false
        panel.contentMinSize = NSSize(width: 360, height: 340)
        panel.delegate = self
        panels[target] = panel
        let root = SurfaceWindowContent(panel: panel, content: content)
            .environment(host).environment(owner)
        panel.contentView = NSHostingView(rootView: root)
        panel.setContentSize(size)
        panel.center()
        if let screen = owner.nsWindow?.screen {
            let bounds = screen.visibleFrame
            var rect = panel.frame
            rect.size.width = min(bounds.width, rect.width)
            rect.size.height = min(bounds.height, rect.height)
            rect.origin.x = max(bounds.minX, min(bounds.maxX - rect.width, (owner.nsWindow?.frame.maxX ?? bounds.maxX) - rect.width - 20))
            rect.origin.y = bounds.midY - rect.height / 2
            panel.setFrame(rect, display: false)
        }
        // An agent surfacing a page must leave keyboard focus in the composer.
        panel.orderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? NSPanel,
              let key = panels.first(where: { $0.value === panel })?.key else { return }
        panels.removeValue(forKey: key)
        if automatic[key.thread] == key { automatic.removeValue(forKey: key.thread) }
        panel.contentView = nil
    }
}

private struct SurfaceWindowContent<Content: View>: View {
    @Environment(WindowModel.self) private var owner
    @Environment(HostStore.self) private var host
    let panel: NSPanel
    let content: (Bool) -> Content
    @State private var visible = false

    var body: some View {
        content(visible)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear { visible = panel.occlusionState.contains(.visible) }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification, object: panel)) { _ in
                visible = panel.occlusionState.contains(.visible)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { event in
                if let closed = event.object as? NSWindow, closed === owner.nsWindow { panel.close() }
            }
            .onChange(of: host.connection) { _, connection in
                if connection != .connected { panel.close() }
            }
    }
}

private struct FloatingBrowser: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var owner
    let thread: VPThreadSummary
    let pageID: String
    let space: VPBrowserSpace
    let visible: Bool
    @State private var browser = ThreadBrowserStore()

    var body: some View {
        BrowserPanel(threadID: thread.id, surfaceID: pageID, agentName: VeilLabels.driver(thread.driver),
                     browser: browser, isActive: visible, onClose: {
            Task { await browser.closePage(surfaceID: pageID, threadID: thread.id, host: host, onSync: synced) }
        }, onRefresh: {
            await browser.refresh(threadID: thread.id, host: host, onSync: synced)
        })
        .task {
            browser.applySpace(space, client: host.surfaceClient)
            await browser.poll(threadID: thread.id, host: host, onSync: synced)
        }
        .onDisappear { browser.stopAll() }
    }

    private func synced(_ pages: [VPBrowserPage]) {
        guard !Task.isCancelled, !pages.contains(where: { $0.surfaceID == pageID }) else { return }
        owner.surfaceWindows.close(.browser(thread.id, pageID))
    }
}

struct DetachedSurface: View {
    @Environment(WindowModel.self) private var owner
    let target: SurfaceWindows.Target

    var body: some View {
        ContentUnavailableView {
            Label("surface.window.open", systemImage: "macwindow.on.rectangle")
        } actions: {
            Button("surface.window.show") { owner.surfaceWindows.show(target) }
            Button("surface.window.dock") { owner.surfaceWindows.close(target) }
        }
    }
}
