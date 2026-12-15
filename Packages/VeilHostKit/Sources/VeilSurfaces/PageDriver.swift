import Foundation
import os

/// A frame and the document it shows now. A document is identified by the
/// frame's loader id: a new document means a new loader (§6.2.5).
public struct FrameRecord: Sendable, Equatable {
    public var id: String
    public var parent: String?
    public var loader: String
    public var url: String
    /// The DevTools session serving the frame: nil for the page's own session,
    /// a child session for an out-of-process iframe.
    public var session: String?
}

public struct DialogInfo: Sendable, Equatable {
    public var id: Int
    public var type: String
    public var message: String
    public var defaultPrompt: String
    public var url: String
}

/// A console message or failed request, kept per page in a bounded buffer (§7.2.4).
public struct Diagnostic: Sendable, Equatable {
    public enum Kind: String, Sendable { case console, network }
    public var seq: Int
    public var kind: Kind
    public var level: String
    public var text: String
    public var method: String?
    public var url: String?
    public var status: Int?
    public var timestampMs: Int64
}

/// A download tracked through the kernel's download events.
public struct DownloadRecord: Sendable, Equatable {
    public var id: Int
    public var name: String
    public var path: String
    public var url: String
    public var state: String
    public var received: Int64
    public var total: Int64
    public var seq: Int
}

/// Something an action caused that the receipt reports (§7.2.4).
public struct Observation: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case popup(page: Int, url: String)
        case dialog(DialogInfo)
        case download(name: String, path: String)
        case navigated(url: String)
        case fileChooser(backendNodeID: Int?, multiple: Bool)
        case permission(id: Int, origin: String, permissions: [String])
        case navigationBlocked(url: String)
        case crashed
    }
    public var seq: Int
    public var kind: Kind
}

/// One page's DevTools plumbing (browser design §5.9):
/// best-effort session preparation on a short time limit, auto-attached
/// out-of-process iframes, frame and document tracking, network activity for
/// the idle judgment, diagnostics, and the dialog gate.
public final class PageDriver: Sendable {
    public let page: Int
    public let channel: DevToolsChannel

    private struct State {
        var frames: [String: FrameRecord] = [:]
        var mainFrame: String?
        var worlds: [String: Int] = [:]
        var inflight: [String: (method: String, url: String)] = [:]
        var lastNetworkActivity = ContinuousClock.now
        var diagnostics: [Diagnostic] = []
        var observations: [Observation] = []
        var downloads: [Int: DownloadRecord] = [:]
        var seq = 0
        var dialog: DialogInfo?
        var lifecycle: [String: Set<String>] = [:]
        var title = ""
        var url = ""
        var loading = false
        var canGoBack = false
        var canGoForward = false
        var consoleCapture = false
        var humanControlled = false
        var mainNavigations = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    static let diagnosticsLimit = 500
    static let worldName = "veil-control"

    public init(page: Int, channel: DevToolsChannel) {
        self.page = page
        self.channel = channel
    }

    // MARK: Preparation

    /// Prepares the page's session. Each step is best effort with a short limit:
    /// a navigation that has not committed holds replies back, and preparation
    /// must never eat an action's time (§7.2.9).
    public func start(consoleCapture: Bool) async {
        state.withLock { $0.consoleCapture = consoleCapture }
        let events = channel.events()
        Task.detached { [weak self] in
            for await event in events { self?.handle(event) }
        }
        await prepare(session: nil)
        if let tree = try? await channel.call("Page.getFrameTree", timeout: .seconds(2)) { absorb(tree["frameTree"], session: nil, parent: nil) }
    }

    private func prepare(session: String?) async {
        let capture = state.withLock { $0.consoleCapture }
        var steps: [(String, JSON)] = [
            ("Page.enable", [:]), ("Page.setLifecycleEventsEnabled", ["enabled": true]), ("Network.enable", [:]),
            ("Target.setAutoAttach", ["autoAttach": true, "waitForDebuggerOnStart": true, "flatten": true]),
        ]
        if session == nil { steps.append(("Page.setInterceptFileChooserDialog", ["enabled": true])) }
        if capture { steps.append(("Runtime.enable", [:])) }
        await withTaskGroup(of: Void.self) { group in
            for (method, params) in steps {
                group.addTask { [channel] in _ = try? await channel.call(method, params, session: session, timeout: .seconds(2)) }
            }
        }
    }

    /// Turns console capture on or off; the runtime domain is visible to pages,
    /// so it is only on for loopback and declared sites (§7.2.10).
    public func setConsoleCapture(_ on: Bool) async {
        let changed = state.withLock { state -> Bool in
            defer { state.consoleCapture = on }
            return state.consoleCapture != on
        }
        guard changed else { return }
        let sessions = [nil] + Set(state.withLock { $0.frames.values.compactMap(\.session) }).map(Optional.some)
        for session in sessions { _ = try? await channel.call(on ? "Runtime.enable" : "Runtime.disable", session: session, timeout: .seconds(2)) }
    }

    /// A CDP Frame carries its hash route separately from its base URL.
    /// Keep it in the tab identity just like navigatedWithinDocument does.
    private static func frameURL(_ frame: JSON) -> String {
        let url = frame["url"]?.string ?? ""
        guard let fragment = frame["urlFragment"]?.string, !fragment.isEmpty, !url.contains("#") else { return url }
        return url + (fragment.hasPrefix("#") ? fragment : "#" + fragment)
    }

    private func absorb(_ tree: JSON?, session: String?, parent: String?) {
        guard let tree, let frame = tree["frame"], let id = frame["id"]?.string else { return }
        state.withLock { state in
            let record = FrameRecord(id: id, parent: parent ?? frame["parentId"]?.string, loader: frame["loaderId"]?.string ?? "",
                                     url: Self.frameURL(frame), session: session)
            state.frames[id] = record
            if parent == nil, session == nil { state.mainFrame = id }
        }
        for child in tree["childFrames"]?.array ?? [] { absorb(child, session: session, parent: id) }
    }

    // MARK: Events

    public func setHumanControlled(_ active: Bool) {
        state.withLock { $0.humanControlled = active }
    }

    public struct NavigationBaseline: Sendable {
        public var mainFrameID: String?
        public var loader: String?
        public var mainNavigations: Int
        public var seq: Int
    }

    public enum NavigationExpectation: Sendable {
        case loader(String)
        case newDocument
        case historyChange
        case sameDocument
    }

    private static func lifecycleKey(_ frame: String, _ loader: String) -> String {
        "\(frame)|\(loader)"
    }

    private func record(_ kind: Observation.Kind) {
        state.withLock { state in
            guard !state.humanControlled else { return }
            state.seq += 1
            state.observations.append(Observation(seq: state.seq, kind: kind))
            if state.observations.count > 200 { state.observations.removeFirst(state.observations.count - 200) }
        }
    }

    private func diagnose(_ kind: Diagnostic.Kind, level: String, text: String, method: String? = nil, url: String? = nil, status: Int? = nil) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        state.withLock { state in
            guard !state.humanControlled else { return }
            state.seq += 1
            state.diagnostics.append(Diagnostic(seq: state.seq, kind: kind, level: level, text: String(text.prefix(500)), method: method, url: url,
                                                status: status, timestampMs: nowMs))
            if state.diagnostics.count > Self.diagnosticsLimit { state.diagnostics.removeFirst(state.diagnostics.count - Self.diagnosticsLimit) }
        }
    }

    private static func isIgnoredInternalURL(_ url: String?) -> Bool {
        guard let lowered = url?.lowercased() else { return false }
        return lowered.hasPrefix("chrome-extension://") || lowered.hasPrefix("devtools://")
    }

    private func handle(_ event: CDPEvent) {
        let params = event.params
        switch event.method {
        case "Target.attachedToTarget":
            guard let child = params["sessionId"]?.string, let info = params["targetInfo"] else { return }
            Task.detached { [weak self] in await self?.attached(session: child, info: info) }
        case "Target.detachedFromTarget":
            guard let child = params["sessionId"]?.string else { return }
            state.withLock { state in
                for (id, frame) in state.frames where frame.session == child {
                    state.frames[id] = nil
                    state.lifecycle = state.lifecycle.filter { !$0.key.hasPrefix(id + "|") }
                    state.worlds = state.worlds.filter { !$0.key.hasPrefix(id + "|") }
                }
                state.inflight = state.inflight.filter { !$0.key.hasPrefix(child) }
            }
        case "Page.frameAttached":
            guard let id = params["frameId"]?.string else { return }
            state.withLock { state in
                if state.frames[id] == nil {
                    state.frames[id] = FrameRecord(id: id, parent: params["parentFrameId"]?.string, loader: "", url: "", session: event.session)
                }
            }
        case "Page.frameNavigated":
            guard let frame = params["frame"], let id = frame["id"]?.string else { return }
            let loader = frame["loaderId"]?.string ?? ""
            let url = Self.frameURL(frame)
            let isMain = state.withLock { state -> Bool in
                let existing = state.frames[id]
                state.frames[id] = FrameRecord(id: id, parent: frame["parentId"]?.string ?? existing?.parent, loader: loader, url: url,
                                               session: existing?.session ?? event.session)
                state.worlds = state.worlds.filter { !$0.key.hasPrefix(id + "|") }
                let keepKey = Self.lifecycleKey(id, loader)
                state.lifecycle = state.lifecycle.filter { !$0.key.hasPrefix(id + "|") || $0.key == keepKey }
                let main = frame["parentId"] == nil && event.session == nil
                if main {
                    state.mainFrame = id
                    state.mainNavigations += 1
                    if let childSession = event.session {
                        state.inflight = state.inflight.filter { !$0.key.hasPrefix(childSession) }
                    } else {
                        state.inflight.removeAll()
                    }
                    state.lastNetworkActivity = .now
                }
                return main
            }
            if isMain { record(.navigated(url: url)) }
        case "Page.navigatedWithinDocument":
            guard let id = params["frameId"]?.string, let url = params["url"]?.string else { return }
            let isMain = state.withLock { state -> Bool in
                state.frames[id]?.url = url
                let main = id == state.mainFrame
                if main {
                    let loader = state.frames[id]?.loader ?? ""
                    state.lifecycle[Self.lifecycleKey(id, loader)]?.remove("networkIdle")
                    state.lastNetworkActivity = .now
                }
                return main
            }
            if isMain { record(.navigated(url: url)) }
        case "Page.frameDetached":
            guard let id = params["frameId"]?.string else { return }
            if params["reason"]?.string != "swap" {
                state.withLock { state in
                    state.frames.removeValue(forKey: id)
                    state.lifecycle = state.lifecycle.filter { !$0.key.hasPrefix(id + "|") }
                    state.worlds = state.worlds.filter { !$0.key.hasPrefix(id + "|") }
                }
            }
        case "Page.lifecycleEvent":
            guard let id = params["frameId"]?.string, let name = params["name"]?.string else { return }
            state.withLock { state in
                let loader = params["loaderId"]?.string ?? state.frames[id]?.loader ?? ""
                guard !loader.isEmpty else { return }
                let key = Self.lifecycleKey(id, loader)
                if name == "init" {
                    state.lifecycle[key] = ["init"]
                } else {
                    state.lifecycle[key, default: []].insert(name)
                }
            }
        case "Page.fileChooserOpened":
            record(.fileChooser(backendNodeID: params["backendNodeId"]?.int, multiple: params["mode"]?.string == "selectMultiple"))
        case "Network.requestWillBeSent":
            guard let id = params["requestId"]?.string else { return }
            let url = params["request"]?["url"]?.string ?? ""
            guard !Self.isIgnoredInternalURL(url) else { return }
            let key = (event.session ?? "") + id
            state.withLock { state in
                state.inflight[key] = (params["request"]?["method"]?.string ?? "GET", url)
                state.lastNetworkActivity = .now
            }
        case "Network.loadingFinished", "Network.requestServedFromCache", "Network.dataReceived":
            guard let id = params["requestId"]?.string else { return }
            let key = (event.session ?? "") + id
            state.withLock { state in
                let tracked = state.inflight[key] != nil
                if event.method == "Network.loadingFinished" { state.inflight[key] = nil }
                if tracked { state.lastNetworkActivity = .now }
            }
        case "Network.loadingFailed":
            guard let id = params["requestId"]?.string else { return }
            let request = state.withLock { state -> (method: String, url: String)? in
                let removed = state.inflight.removeValue(forKey: (event.session ?? "") + id)
                if removed != nil { state.lastNetworkActivity = .now }
                return removed
            }
            if params["canceled"]?.bool != true, let request, !Self.isIgnoredInternalURL(request.url) {
                diagnose(.network, level: "error", text: params["errorText"]?.string ?? "failed", method: request.method, url: request.url)
            }
        case "Network.responseReceived":
            guard let response = params["response"], let status = response["status"]?.int, status >= 400 else { return }
            guard !Self.isIgnoredInternalURL(response["url"]?.string) else { return }
            let type = params["type"]?.string ?? ""
            guard ["Document", "XHR", "Fetch", "Script", "Stylesheet", "Other"].contains(type) else { return }
            let method = state.withLock { $0.inflight[(event.session ?? "") + (params["requestId"]?.string ?? "")]?.method }
            diagnose(.network, level: "error", text: "HTTP \(status)", method: method ?? "GET", url: response["url"]?.string, status: status)
        case "Runtime.consoleAPICalled":
            let rawType = (params["type"]?.string ?? "log").lowercased()
            let level: String = switch rawType {
            case "error", "assert": "error"
            case "warning", "warn": "warn"
            case "info": "info"
            case "debug", "trace": "debug"
            case "log": "log"
            default: "log"
            }
            let text = (params["args"]?.array ?? []).map { arg in arg["value"]?.string ?? arg["description"]?.string ?? arg["value"].map(\.text) ?? "" }
                .joined(separator: " ")
            let callURL = params["stackTrace"]?["callFrames"]?.array?.first?["url"]?.string
            diagnose(.console, level: level, text: text, url: callURL)
        case "Runtime.exceptionThrown":
            let details = params["exceptionDetails"]
            let text = details?["exception"]?["description"]?.string ?? details?["text"]?.string ?? "Uncaught exception"
            diagnose(.console, level: "error", text: text.hasPrefix("Uncaught") ? text : "Uncaught " + text, url: details?["url"]?.string)
        default:
            break
        }
    }

    private func attached(session child: String, info: JSON) async {
        let type = info["type"]?.string ?? ""
        if type == "iframe", let target = info["targetId"]?.string {
            state.withLock { state in
                state.frames[target] = FrameRecord(id: target, parent: state.frames[target]?.parent, loader: state.frames[target]?.loader ?? "",
                                                   url: info["url"]?.string ?? "", session: child)
            }
            await prepare(session: child)
            if let tree = try? await channel.call("Page.getFrameTree", session: child, timeout: .seconds(2)) {
                let parent = state.withLock { $0.frames[target]?.parent }
                absorb(tree["frameTree"], session: child, parent: parent)
            }
            _ = try? await channel.call("Runtime.runIfWaitingForDebugger", session: child, timeout: .seconds(2))
        } else {
            // Workers and the like: let them run, and stay out of their way.
            _ = try? await channel.call("Runtime.runIfWaitingForDebugger", session: child, timeout: .seconds(2))
            _ = try? await channel.call("Target.detachFromTarget", ["sessionId": JSON(child)], timeout: .seconds(2))
        }
    }

    /// Events the kernel reports for this page (see protocol.h).
    public func handleKernel(_ event: JSON) {
        switch event["ev"]?.string {
        case "title": state.withLock { $0.title = event["title"]?.string ?? "" }
        case "address": state.withLock { $0.url = event["url"]?.string ?? "" }
        case "loading":
            state.withLock { state in
                state.loading = event["loading"]?.bool ?? false
                state.canGoBack = event["back"]?.bool ?? false
                state.canGoForward = event["forward"]?.bool ?? false
            }
        case "loadEnd":
            state.withLock { state in
                guard let main = state.mainFrame, let loader = state.frames[main]?.loader, !loader.isEmpty else { return }
                let key = Self.lifecycleKey(main, loader)
                state.lifecycle[key, default: []].formUnion(["DOMContentLoaded", "load"])
            }
        case "dialogOpened":
            let dialog = DialogInfo(id: event["id"]?.int ?? 0, type: event["type"]?.string ?? "alert", message: event["message"]?.string ?? "",
                                    defaultPrompt: event["defaultPrompt"]?.string ?? "", url: event["url"]?.string ?? "")
            state.withLock { $0.dialog = dialog }
            channel.setBlocked(true)
            record(.dialog(dialog))
        case "dialogClosed":
            let cleared = state.withLock { state -> Bool in
                guard state.dialog?.id == event["id"]?.int else { return false }
                state.dialog = nil
                return true
            }
            if cleared { channel.setBlocked(false) }
        case "download":
            let dlID = event["id"]?.int ?? 0
            let dlState = event["state"]?.string ?? "started"
            let name = event["name"]?.string ?? ""
            let path = event["path"]?.string ?? ""
            let dlURL = event["url"]?.string ?? ""
            let received = Int64(event["received"]?.int ?? 0)
            let total = Int64(event["total"]?.int ?? 0)
            state.withLock { state in
                guard !state.humanControlled else { return }
                state.seq += 1
                let prev = state.downloads[dlID]
                state.downloads[dlID] = DownloadRecord(
                    id: dlID,
                    name: name.isEmpty ? (prev?.name ?? "") : name,
                    path: path.isEmpty ? (prev?.path ?? "") : path,
                    url: dlURL.isEmpty ? (prev?.url ?? "") : dlURL,
                    state: dlState,
                    received: received,
                    total: total,
                    seq: state.seq
                )
                if dlState == "started" {
                    state.observations.append(Observation(seq: state.seq, kind: .download(name: name, path: path)))
                    if state.observations.count > 200 { state.observations.removeFirst(state.observations.count - 200) }
                }
            }
        case "fileChooser":
            record(.fileChooser(backendNodeID: nil, multiple: event["mode"]?.string == "multiple"))
        case "permissionPrompt":
            record(.permission(id: event["id"]?.int ?? 0, origin: event["origin"]?.string ?? "",
                               permissions: event["permissions"]?.array?.compactMap(\.string) ?? []))
        case "navigationBlocked":
            record(.navigationBlocked(url: event["url"]?.string ?? ""))
        case "crashed":
            record(.crashed)
        default:
            break
        }
    }

    /// A page this page opened (popup or new-tab link), reported on the opener.
    public func openedPage(_ page: Int, url: String) { record(.popup(page: page, url: url)) }

    // MARK: Queries

    public var title: String { state.withLock { $0.title } }
    public var url: String { state.withLock { $0.url } }
    public var loading: Bool { state.withLock { $0.loading } }
    public var history: (back: Bool, forward: Bool) { state.withLock { ($0.canGoBack, $0.canGoForward) } }
    public var dialog: DialogInfo? { state.withLock { $0.dialog } }
    public var mainFrame: FrameRecord? { state.withLock { state in state.mainFrame.flatMap { state.frames[$0] } } }
    public var frames: [FrameRecord] { state.withLock { Array($0.frames.values) } }
    public var currentSeq: Int { state.withLock { $0.seq } }
    public var mainNavigations: Int { state.withLock { $0.mainNavigations } }

    public func frame(_ id: String) -> FrameRecord? { state.withLock { $0.frames[id] } }

    public func lifecycle(_ frame: String) -> Set<String> {
        state.withLock { state in
            let loader = state.frames[frame]?.loader ?? ""
            return state.lifecycle[Self.lifecycleKey(frame, loader)] ?? []
        }
    }

    public func navigationBaseline() -> NavigationBaseline {
        state.withLock { state in
            let loader = state.mainFrame.flatMap { state.frames[$0]?.loader }
            return NavigationBaseline(mainFrameID: state.mainFrame, loader: loader, mainNavigations: state.mainNavigations, seq: state.seq)
        }
    }

    public func observations(after seq: Int) -> [Observation] { state.withLock { $0.observations.filter { $0.seq > seq } } }

    public func diagnostics(after seq: Int) -> [Diagnostic] { state.withLock { $0.diagnostics.filter { $0.seq > seq } } }

    public func downloads(after seq: Int) -> [DownloadRecord] {
        state.withLock { $0.downloads.values.filter { $0.seq > seq }.sorted { $0.seq < $1.seq } }
    }

    public func latestDownload(id: Int) -> DownloadRecord? { state.withLock { $0.downloads[id] } }

    /// Requests in flight and how long the network has been quiet.
    public var network: (inflight: Int, quietFor: Duration) {
        state.withLock { ($0.inflight.count, ContinuousClock.now - $0.lastNetworkActivity) }
    }

    private static func isLoadStateReady(_ waitUntil: String, events: Set<String>, state: State) -> Bool {
        switch waitUntil {
        case "domcontentloaded":
            return events.contains("DOMContentLoaded") || events.contains("load")
        case "networkidle":
            if events.contains("networkIdle") { return true }
            let docReady = events.contains("load") || events.contains("DOMContentLoaded") || !state.loading
            let quiet = ContinuousClock.now - state.lastNetworkActivity >= .milliseconds(500)
            return docReady && state.inflight.isEmpty && quiet
        default:
            return events.contains("load")
        }
    }

    /// Evaluates whether `mainFrame` has reached `domcontentloaded`, `load`, or `networkidle` (500 ms quiet, §7.1.5).
    public func hasReachedLoadState(_ waitUntil: String) -> Bool {
        state.withLock { state in
            guard let main = state.mainFrame, let loader = state.frames[main]?.loader else { return false }
            let events = state.lifecycle[Self.lifecycleKey(main, loader)] ?? []
            return Self.isLoadStateReady(waitUntil, events: events, state: state)
        }
    }

    /// Evaluates navigation commit + load-state readiness bound to a specific navigation baseline.
    public func navigationProgress(waitUntil: String, expectation: NavigationExpectation, after baseline: NavigationBaseline) -> (committed: Bool, ready: Bool) {
        state.withLock { state in
            guard let main = state.mainFrame, let current = state.frames[main] else { return (false, false) }
            let currentLoader = current.loader
            let committed: Bool
            switch expectation {
            case let .loader(targetLoader):
                committed = !currentLoader.isEmpty && (currentLoader == targetLoader || (state.mainNavigations > baseline.mainNavigations && currentLoader != baseline.loader))
            case .newDocument:
                committed = state.mainNavigations > baseline.mainNavigations && !currentLoader.isEmpty && currentLoader != baseline.loader
            case .historyChange:
                let crossDoc = state.mainNavigations > baseline.mainNavigations && !currentLoader.isEmpty && currentLoader != baseline.loader
                let sameDoc = state.observations.contains {
                    guard $0.seq > baseline.seq else { return false }
                    if case .navigated = $0.kind { return true }
                    return false
                }
                committed = crossDoc || sameDoc
            case .sameDocument:
                committed = true
            }
            guard committed else { return (false, false) }
            let events = state.lifecycle[Self.lifecycleKey(main, currentLoader)] ?? []
            return (true, Self.isLoadStateReady(waitUntil, events: events, state: state))
        }
    }

    /// Frames in search order: the main frame, its same-process descendants, then out-of-process ones (§6.2.6).
    public var framesInSearchOrder: [FrameRecord] {
        let (all, main) = state.withLock { (Array($0.frames.values), $0.mainFrame) }
        return all.sorted { lhs, rhs in
            func rank(_ frame: FrameRecord) -> Int { frame.id == main ? 0 : (frame.session == nil ? 1 : 2) }
            return (rank(lhs), lhs.id) < (rank(rhs), rhs.id)
        }
    }

    // MARK: Calls

    public func call(_ method: String, _ params: JSON = [:], frame: String? = nil, timeout: Duration = .seconds(15)) async throws -> JSON {
        let session = frame.flatMap { self.frame($0)?.session }
        return try await channel.call(method, params, session: session, timeout: timeout)
    }

    /// The control layer's isolated world in a frame's current document, with the helpers installed.
    public func world(frame id: String) async throws -> Int {
        guard let frame = frame(id) else { throw CDPError.closed }
        let key = "\(id)|\(frame.loader)"
        if let existing = state.withLock({ $0.worlds[key] }) { return existing }
        let created = try await channel.call("Page.createIsolatedWorld", ["frameId": JSON(id), "worldName": JSON(Self.worldName)],
                                             session: frame.session, timeout: .seconds(5))
        guard let context = created["executionContextId"]?.int else { throw CDPError.remote(code: 0, message: "no isolated world") }
        _ = try await channel.call("Runtime.evaluate", ["expression": JSON(PageScript.fullSource), "contextId": JSON(context), "returnByValue": true],
                                   session: frame.session, timeout: .seconds(5))
        state.withLock { $0.worlds[key] = context }
        return context
    }

    /// Calls one of the helpers with the frame's isolated world as `this`.
    public func helper(_ name: String, frame: String, _ arguments: [JSON] = [], timeout: Duration = .seconds(5)) async throws -> JSON {
        let context = try await world(frame: frame)
        let result = try await call("Runtime.callFunctionOn", [
            "functionDeclaration": JSON("function(...a) { return globalThis.__veil.\(name)(...a); }"),
            "executionContextId": JSON(context), "arguments": .array(arguments.map { ["value": $0] }),
            "returnByValue": true, "awaitPromise": true,
        ], frame: frame, timeout: timeout)
        if let exception = result["exceptionDetails"] { throw CDPError.remote(code: -1, message: exception["exception"]?["description"]?.string ?? "script error") }
        return result["result"]?["value"] ?? .null
    }

    /// Resolves a node into the isolated world of its frame.
    public func object(backendNodeID: Int, frame: String) async throws -> String {
        let context = try await world(frame: frame)
        let resolved = try await call("DOM.resolveNode", ["backendNodeId": JSON(backendNodeID), "executionContextId": JSON(context),
                                                          "objectGroup": "veil"], frame: frame, timeout: .seconds(5))
        guard let id = resolved["object"]?["objectId"]?.string else { throw CDPError.remote(code: 0, message: "node not found") }
        return id
    }

    /// Calls a helper with a node as its first argument.
    public func helper(_ name: String, node backendNodeID: Int, frame: String, _ arguments: [JSON] = [], timeout: Duration = .seconds(5)) async throws -> JSON {
        let object = try await object(backendNodeID: backendNodeID, frame: frame)
        let result: JSON
        do {
            result = try await call("Runtime.callFunctionOn", [
                "functionDeclaration": JSON("function(...a) { return globalThis.__veil.\(name)(this, ...a); }"),
                "objectId": JSON(object), "arguments": .array(arguments.map { ["value": $0] }), "returnByValue": true, "awaitPromise": true,
            ], frame: frame, timeout: timeout)
        } catch {
            _ = try? await call("Runtime.releaseObject", ["objectId": JSON(object)], frame: frame, timeout: .seconds(2))
            throw error
        }
        _ = try? await call("Runtime.releaseObject", ["objectId": JSON(object)], frame: frame, timeout: .seconds(2))
        if let exception = result["exceptionDetails"] { throw CDPError.remote(code: -1, message: exception["exception"]?["description"]?.string ?? "script error") }
        return result["result"]?["value"] ?? .null
    }

    /// Runs a helper that returns elements and maps them to backend node ids.
    public func elements(_ name: String, frame: String, _ arguments: [JSON]) async throws -> [Int] {
        let context = try await world(frame: frame)
        let result = try await call("Runtime.callFunctionOn", [
            "functionDeclaration": JSON("function(...a) { return globalThis.__veil.\(name)(...a); }"),
            "executionContextId": JSON(context), "arguments": .array(arguments.map { ["value": $0] }), "objectGroup": "veil",
        ], frame: frame, timeout: .seconds(5))
        if let exception = result["exceptionDetails"] {
            let message = exception["exception"]?["description"]?.string ?? ""
            throw message.contains("invalid_selector") ? LocatorFailure.invalidSelector : CDPError.remote(code: -1, message: message)
        }
        guard let array = result["result"]?["objectId"]?.string else { return [] }
        do {
            let properties = try await call("Runtime.getProperties", ["objectId": JSON(array), "ownProperties": true], frame: frame)
            var ids: [Int] = []
            for property in properties["result"]?.array ?? [] {
                guard Int(property["name"]?.string ?? "") != nil, let object = property["value"]?["objectId"]?.string else { continue }
                if let node = try? await call("DOM.describeNode", ["objectId": JSON(object)], frame: frame), let id = node["node"]?["backendNodeId"]?.int {
                    ids.append(id)
                }
                if ids.count >= 200 { break }
            }
            _ = try? await call("Runtime.releaseObjectGroup", ["objectGroup": "veil"], frame: frame, timeout: .seconds(2))
            return ids
        } catch {
            _ = try? await call("Runtime.releaseObjectGroup", ["objectGroup": "veil"], frame: frame, timeout: .seconds(2))
            throw error
        }
    }

    /// The offset of a frame's viewport in the page's viewport. Same-process
    /// frames report page coordinates already; an out-of-process frame's
    /// coordinates are shifted by its owner's content box.
    public func offset(of frameID: String) async -> (x: Double, y: Double) {
        guard let frame = frame(frameID), frame.session != nil else { return (0, 0) }
        guard let parent = frame.parent, let owner = try? await call("DOM.getFrameOwner", ["frameId": JSON(frameID)], frame: parent),
              let node = owner["backendNodeId"]?.int,
              let box = try? await call("DOM.getBoxModel", ["backendNodeId": JSON(node)], frame: parent),
              let content = box["model"]?["content"]?.array?.compactMap(\.double), content.count >= 2
        else { return (0, 0) }
        let base = await offset(of: parent)
        return (base.x + content[0], base.y + content[1])
    }

    /// Clears the record of a crashed renderer so the next calls start clean.
    public func reset() {
        state.withLock { state in
            state.frames = [:]
            state.mainFrame = nil
            state.lifecycle = [:]
            state.worlds = [:]
            state.inflight = [:]
            state.dialog = nil
        }
        channel.setBlocked(false)
        channel.failPending(.closed)
    }
}
