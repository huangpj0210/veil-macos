import Foundation

/// A step that could not be done, with the stable code and what the agent needs next (§7.2.5).
public struct StepFailure: Error, Sendable {
    public var code: String
    public var details: [String: JSON]
    /// Worth retrying within the action's time limit (before any input was sent).
    var retryable: Bool

    init(_ code: String, _ details: [String: JSON] = [:], retryable: Bool = false) {
        self.code = code
        self.details = details
        self.retryable = retryable
    }
}

/// Cancelled mid-operation by human takeover or task end (§4.5.4).
struct ActionCancelled: Error, Sendable {}

/// Visual cues for the viewer overlay (§5.2.2). Never awaited; losing one is harmless.
public enum OverlayCue: Sendable, Equatable {
    case cursor(x: Double, y: Double, kind: String, label: String?, moveSeq: UInt64 = 0)
    case pulse(x: Double, y: Double, kind: String)
}

/// Runs one step of a batched action (§7.2.3) on a page: resolve, check
/// actionability, scroll with real wheel input, act with real input, verify.
struct ActionRunner {
    let driver: PageDriver
    let refs: RefRegistry
    let answerDialog: @Sendable (Int, Bool, String) -> Void
    let cue: @Sendable (OverlayCue) -> Void
    var emitCursor: @Sendable (Double, Double, String, String?) async -> Void = { _, _, _, _ in }
    var clipboardRead: (@Sendable () -> [ClipboardItem])? = nil
    var downloadsDirectory: String? = nil
    var allowDownloadSite: (@Sendable (String) async throws -> Void)? = nil
    var onDownloadSaved: (@Sendable (String, String, String, Int) -> Void)? = nil
    var isCancelled: @Sendable () -> Bool = { false }
    var allowExpressions = false
    var batchStartSeq: Int = 0
    var observationFloor: Int = 0
    var actionTimeout: Duration = .seconds(3)

    private static func finiteDouble(_ value: JSON?, field: String) throws -> Double {
        guard let number = value?.double, number.isFinite else {
            throw StepFailure("invalid_argument", ["field": JSON(field), "expected": "a finite number"])
        }
        return number
    }

    private static func optionalFiniteDouble(_ value: JSON?, field: String, default fallback: Double = 0) throws -> Double {
        guard let value, !value.isNull else { return fallback }
        return try finiteDouble(value, field: field)
    }

    private static func clampedInt(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        let capped = max(Double(Int.min / 2), min(Double(Int.max / 2), value.rounded()))
        return Int(capped)
    }

    enum Purpose { case click, fill, select, upload, any }

    // MARK: Resolution

    func candidates(_ locator: Locator, in scopeFrames: [FrameRecord]? = nil) async throws -> [ResolvedNode] {
        let frames = scopeFrames ?? driver.framesInSearchOrder
        switch locator {
        case let .ref(ref):
            guard let key = refs.key(for: ref) else { throw StepFailure("stale_ref", ["ref": JSON("@\(ref)")]) }
            guard let frame = driver.frame(key.frame), frame.loader == key.loader else { throw StepFailure("stale_ref", ["ref": JSON("@\(ref)")]) }
            guard (try? await driver.call("DOM.resolveNode", ["backendNodeId": JSON(key.backendNodeID), "objectGroup": "veil"], frame: key.frame, timeout: .seconds(3))) != nil else {
                throw StepFailure("stale_ref", ["ref": JSON("@\(ref)")])
            }
            return [ResolvedNode(frame: key.frame, backendNodeID: key.backendNodeID, key: key)]
        case let .frame(selector, inner):
            let matched = await matchingFrames(for: selector)
            guard !matched.isEmpty else { return [] }
            return try await candidates(inner, in: matched)
        case let .filtered(base, hasText, exactText, visible):
            let all = try await candidates(base, in: frames)
            return try await filterNodes(all, hasText: hasText, exactText: exactText, visible: visible)
        case let .first(base):
            let all = try await candidates(base, in: frames)
            return all.first.map { [$0] } ?? []
        case let .last(base):
            let all = try await candidates(base, in: frames)
            return all.last.map { [$0] } ?? []
        case let .nth(base, index):
            let all = try await candidates(base, in: frames)
            return all.indices.contains(index) ? [all[index]] : []
        case let .role(role, name, exact):
            for frame in frames {
                let params: JSON = frame.session == nil && frame.id != driver.mainFrame?.id ? ["frameId": JSON(frame.id)] : [:]
                guard let tree = try? await driver.call("Accessibility.getFullAXTree", params, frame: frame.id, timeout: .seconds(5)) else { continue }
                var found: [ResolvedNode] = []
                for node in tree["nodes"]?.array ?? [] where node["ignored"]?.bool != true {
                    guard let backend = node["backendDOMNodeId"]?.int else { continue }
                    let nodeRole = SnapshotBuilder.role(node["role"]?["value"]?.string ?? "")
                    guard nodeRole.caseInsensitiveCompare(role) == .orderedSame || (role == "img" && nodeRole == "image") else { continue }
                    if let name {
                        let actual = (node["name"]?["value"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        guard exact ? actual == name : actual.localizedCaseInsensitiveContains(name) else { continue }
                    }
                    found.append(ResolvedNode(frame: frame.id, backendNodeID: backend, key: NodeKey(frame: frame.id, loader: frame.loader, backendNodeID: backend)))
                }
                if !found.isEmpty { return found }
            }
            return []
        case let .text(text, exact):
            return try await byHelper("byText", [JSON(text), JSON(exact)], in: frames)
        case let .label(text, exact):
            return try await byHelper("byLabel", [JSON(text), JSON(exact)], in: frames)
        case let .placeholder(text, exact):
            return try await byHelper("byPlaceholder", [JSON(text), JSON(exact)], in: frames)
        case let .testID(id):
            let escaped = id.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            return try await byHelper("queryAll", [JSON("[data-testid=\"\(escaped)\"]")], in: frames)
        case let .css(selector):
            return try await byHelper("queryAll", [JSON(selector)], in: frames)
        }
    }

    private func byHelper(_ name: String, _ arguments: [JSON], in frames: [FrameRecord]? = nil) async throws -> [ResolvedNode] {
        for frame in (frames ?? driver.framesInSearchOrder) {
            let ids: [Int]
            do { ids = try await driver.elements(name, frame: frame.id, arguments) } catch LocatorFailure.invalidSelector {
                throw StepFailure("invalid_argument", ["field": "target", "expected": JSON("a valid CSS selector after css=")])
            } catch { continue }
            if !ids.isEmpty { return ids.map { ResolvedNode(frame: frame.id, backendNodeID: $0, key: NodeKey(frame: frame.id, loader: frame.loader, backendNodeID: $0)) } }
        }
        return []
    }

    func state(_ node: ResolvedNode) async -> JSON { (try? await driver.helper("state", node: node.backendNodeID, frame: node.frame)) ?? ["state": "detached"] }

    static func usable(_ state: JSON, for purpose: Purpose) -> String? {
        guard state["state"]?.string == "ok" else { return "detached" }
        let visible = state["visible"]?.bool ?? false, disabled = state["disabled"]?.bool ?? false
        switch purpose {
        case .any: return nil
        case .upload: return disabled ? "disabled" : nil
        case .click, .select: return !visible ? "hidden" : (disabled ? "disabled" : nil)
        case .fill:
            if !visible { return "hidden" }
            if disabled { return "disabled" }
            if state["editable"]?.bool != true { return "not_editable" }
            return state["readonly"]?.bool == true ? "readonly" : nil
        }
    }

    func describe(_ node: ResolvedNode, state: JSON) async -> JSON {
        var entry: [String: JSON] = ["ref": JSON("@\(refs.ref(for: node.key))")]
        if let partial = try? await driver.call("Accessibility.getPartialAXTree", ["backendNodeId": JSON(node.backendNodeID), "fetchRelatives": false], frame: node.frame, timeout: .seconds(3)),
           let first = partial["nodes"]?.array?.first(where: { $0["backendDOMNodeId"]?.int == node.backendNodeID }) ?? partial["nodes"]?[0] {
            entry["role"] = JSON(SnapshotBuilder.role(first["role"]?["value"]?.string ?? ""))
            entry["name"] = JSON(String((first["name"]?["value"]?.string ?? "").prefix(80)))
        }
        entry["visible"] = JSON(state["visible"]?.bool ?? false)
        if state["disabled"]?.bool == true { entry["disabled"] = true }
        return .object(entry)
    }

    /// Resolves a locator to exactly one node usable for `purpose`, retrying
    /// within the time limit; fails early when the target is missing and the page is idle (§6.2.7).
    func resolve(_ locator: Locator, for purpose: Purpose, deadline: ContinuousClock.Instant) async throws -> ResolvedNode {
        while true {
            if isCancelled() { throw ActionCancelled() }
            if driver.dialog != nil { throw StepFailure("dialog_open") }
            let found = try await candidates(locator)
            var usable: [ResolvedNode] = []
            var reasons: [(ResolvedNode, JSON, String)] = []
            for node in found.prefix(50) {
                let state = await state(node)
                if let reason = Self.usable(state, for: purpose) { reasons.append((node, state, reason)) } else { usable.append(node) }
            }
            if usable.count == 1 { return usable[0] }
            if usable.count > 1 {
                var candidates: [JSON] = []
                for node in usable.prefix(3) { candidates.append(await describe(node, state: await state(node))) }
                throw StepFailure("ambiguous_match", ["count": JSON(usable.count), "candidates": .array(candidates)])
            }
            if found.isEmpty {
                let idle = await idleFor()
                if idle >= 0.5 { throw StepFailure("no_match", ["target": JSON(locator.description), "idleMs": JSON(Self.clampedInt(idle * 1000))]) }
            }
            guard ContinuousClock.now < deadline else {
                if let (node, state, reason) = reasons.first {
                    var details: [String: JSON] = ["reason": JSON(reason == "not_editable" ? "readonly" : reason)]
                    details["candidate"] = await describe(node, state: state)
                    throw StepFailure("not_actionable", details)
                }
                throw StepFailure("no_match", ["target": JSON(locator.description), "idleMs": JSON(Self.clampedInt(await idleFor() * 1000))])
            }
            try await Task.sleep(for: .milliseconds(50))
            if isCancelled() { throw ActionCancelled() }
        }
    }

    /// Seconds the page has been idle: loaded, no requests in flight, no DOM changes.
    func idleFor() async -> Double {
        let network = driver.network
        guard network.inflight == 0, let main = driver.mainFrame,
              let quiet = try? await driver.helper("quiet", frame: main.id, timeout: .seconds(2)),
              quiet["readyState"]?.string == "complete" else { return 0 }
        let networkQuiet = Double(network.quietFor.components.seconds) + Double(network.quietFor.components.attoseconds) / 1e18
        return min(networkQuiet, (quiet["mutationIdleMs"]?.double ?? 0) / 1000)
    }

    // MARK: Geometry and input

    func viewport() async throws -> (width: Double, height: Double) {
        let metrics = try await driver.call("Page.getLayoutMetrics", timeout: .seconds(5))
        return (metrics["cssVisualViewport"]?["clientWidth"]?.double ?? 0, metrics["cssVisualViewport"]?["clientHeight"]?.double ?? 0)
    }

    func center(_ node: ResolvedNode) async throws -> (x: Double, y: Double) {
        let quads = try? await driver.call("DOM.getContentQuads", ["backendNodeId": JSON(node.backendNodeID)], frame: node.frame, timeout: .seconds(5))
        guard let quad = quads?["quads"]?[0]?.array?.compactMap(\.double), quad.count == 8 else {
            throw StepFailure("not_actionable", ["reason": "hidden"], retryable: true)
        }
        let offset = await driver.offset(of: node.frame)
        return (offset.x + (quad[0] + quad[2] + quad[4] + quad[6]) / 4, offset.y + (quad[1] + quad[3] + quad[5] + quad[7]) / 4)
    }

    func mouse(_ type: String, _ x: Double, _ y: Double, button: String = "left", buttons: Int? = nil, clicks: Int = 1, modifiers: Int = 0,
               deltaX: Double = 0, deltaY: Double = 0) async throws {
        var params: [String: JSON] = ["type": JSON(type), "x": JSON(x), "y": JSON(y), "modifiers": JSON(modifiers)]
        if let buttons { params["buttons"] = JSON(buttons) }
        if type == "mouseWheel" {
            params["deltaX"] = JSON(deltaX)
            params["deltaY"] = JSON(deltaY)
        } else if type != "mouseMoved" {
            params["button"] = JSON(button)
            params["clickCount"] = JSON(clicks)
        }
        _ = try await driver.call("Input.dispatchMouseEvent", .object(params), timeout: .seconds(5))
    }

    /// Scrolls with real wheel input in eased steps (≤120 px each), as a user's wheel would (§6.1.6).
    func wheel(at x: Double, _ y: Double, dx: Double, dy: Double) async throws {
        guard x.isFinite, y.isFinite, dx.isFinite, dy.isFinite else {
            throw StepFailure("invalid_argument", ["field": "dx,dy", "expected": "finite numbers"])
        }
        let clampedDX = max(-100_000.0, min(100_000.0, dx))
        let clampedDY = max(-100_000.0, min(100_000.0, dy))
        let distance = max(abs(clampedDX), abs(clampedDY))
        let steps = distance <= 120 ? 1 : min(12, Int(min(distance / 80.0, 12.0).rounded(.up)))
        for _ in 0..<steps {
            if isCancelled() { throw ActionCancelled() }
            try await mouse("mouseWheel", x, y, deltaX: clampedDX / Double(steps), deltaY: clampedDY / Double(steps))
            if steps > 1 {
                try await Task.sleep(for: .milliseconds(8))
                if isCancelled() { throw ActionCancelled() }
            }
        }
    }

    /// The point to act on, scrolled into view and, when asked, hit-tested.
    func actionPoint(_ node: ResolvedNode, hitTest: Bool, purpose: Purpose) async throws -> (x: Double, y: Double) {
        let current = await state(node)
        if let reason = Self.usable(current, for: purpose) {
            throw StepFailure(reason == "detached" ? "stale_ref" : "not_actionable", reason == "detached" ? [:] : ["reason": JSON(reason)], retryable: reason != "detached")
        }
        let view = try await viewport()
        var point = try await center(node)
        func inside(_ p: (x: Double, y: Double)) -> Bool { p.x >= 0 && p.y >= 0 && p.x < view.width && p.y < view.height }
        var attempts = 0
        while !inside(point), attempts < 6 {
            attempts += 1
            let anchor = (try? await driver.helper("scrollPoint", node: node.backendNodeID, frame: node.frame)) ?? [:]
            let offset = await driver.offset(of: node.frame)
            let ax = (anchor["x"]?.double ?? view.width / 2) + offset.x, ay = (anchor["y"]?.double ?? view.height / 2) + offset.y
            let before = point
            let dx = point.x < 0 || point.x >= view.width ? point.x - view.width / 2 : 0
            try await wheel(at: min(max(ax, 1), view.width - 1), min(max(ay, 1), view.height - 1), dx: dx, dy: point.y - view.height / 2)
            try await Task.sleep(for: .milliseconds(30))
            point = try await center(node)
            if abs(point.x - before.x) < 1, abs(point.y - before.y) < 1 { break }
        }
        if !inside(point) {
            _ = try? await driver.call("DOM.scrollIntoViewIfNeeded", ["backendNodeId": JSON(node.backendNodeID)], frame: node.frame, timeout: .seconds(3))
            point = try await center(node)
        }
        guard inside(point) else { throw StepFailure("not_actionable", ["reason": "hidden"], retryable: true) }
        if hitTest { try await checkHit(node, point) }
        return point
    }

    func checkHit(_ node: ResolvedNode, _ point: (x: Double, y: Double)) async throws {
        let offset = await driver.offset(of: node.frame)
        let hit = try await driver.helper("hit", node: node.backendNodeID, frame: node.frame, [JSON(point.x - offset.x), JSON(point.y - offset.y)])
        if hit["ok"]?.bool != true {
            var details: [String: JSON] = ["reason": "covered"]
            if let by = hit["by"], !by.isNull { details["coveredBy"] = by }
            throw StepFailure("not_actionable", details, retryable: true)
        }
    }

    /// Repeats `body` on retryable failures until the deadline. Once input has
    /// reached the page the gesture is never sent again.
    func retrying<T>(until deadline: ContinuousClock.Instant, _ body: (inout Bool) async throws -> T) async throws -> T {
        var inputSent = false
        while true {
            if isCancelled() && !inputSent { throw ActionCancelled() }
            do {
                return try await body(&inputSent)
            } catch let failure as StepFailure where failure.retryable && !inputSent && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
                if isCancelled() { throw ActionCancelled() }
            }
        }
    }

    // MARK: Steps

    /// Runs one step. Returns receipt fields beyond the observations.
    func run(_ kind: String, _ args: JSON, deadline: ContinuousClock.Instant) async throws -> [String: JSON] {
        let label = args["label"]?.string.map { String($0.prefix(60)) }
        func target(_ key: String = "target") throws -> Locator {
            guard let raw = args[key]?.string else { throw StepFailure("invalid_argument", ["field": JSON(key), "expected": JSON(Locator.syntax)]) }
            do { return try Locator.parse(raw) } catch { throw StepFailure("invalid_argument", ["field": JSON(key), "expected": JSON(Locator.syntax)]) }
        }
        var modifiers = 0
        if let rawMods = args["modifiers"], !rawMods.isNull {
            guard let list = rawMods.array else {
                throw StepFailure("invalid_argument", ["field": "modifiers", "expected": "an array of Alt, Control, Meta or Shift"])
            }
            for entry in list {
                guard let name = entry.string, let bit = Keys.modifiers[name] else {
                    throw StepFailure("invalid_argument", ["field": "modifiers", "expected": "Alt, Control, Meta or Shift"])
                }
                modifiers |= bit
            }
        }
        switch kind {
        case "click", "dblclick", "hover":
            let locator = try target()
            let button: String
            if let rawButton = args["button"], !rawButton.isNull {
                guard let value = rawButton.string, ["left", "middle", "right", "back", "forward"].contains(value) else {
                    throw StepFailure("invalid_argument", ["field": "button", "expected": "left, middle, right, back or forward"])
                }
                button = value
            } else {
                button = "left"
            }
            let holdDurationMs = try Self.parseDurationMs(args, default: 0) ?? 0
            let timeoutMillis: Int?
            if let rawTimeout = args["timeoutMs"], !rawTimeout.isNull {
                guard let ms = rawTimeout.int else {
                    throw StepFailure("invalid_argument", ["field": "timeoutMs", "expected": "an integer"])
                }
                timeoutMillis = max(0, min(ms, 120_000))
            } else {
                timeoutMillis = nil
            }
            let actionDeadline = min(deadline, .now + (timeoutMillis.map { .milliseconds($0) } ?? actionTimeout))
            let node = try await resolve(locator, for: .click, deadline: actionDeadline)
            try await retrying(until: actionDeadline) { sent in
                let point = try await actionPoint(node, hitTest: true, purpose: .click)
                await emitCursor(point.x, point.y, kind, label)
                try await mouse("mouseMoved", point.x, point.y, modifiers: modifiers)
                guard kind != "hover" else { sent = true; return }
                try await checkHit(node, point)
                sent = true
                let count = kind == "dblclick" ? 2 : 1
                for click in 1...count {
                    try await mouse("mousePressed", point.x, point.y, button: button, clicks: click, modifiers: modifiers)
                    if holdDurationMs > 0 { try await sleepCancellable(milliseconds: holdDurationMs) }
                    try await mouse("mouseReleased", point.x, point.y, button: button, clicks: click, modifiers: modifiers)
                }
                cue(.pulse(x: point.x, y: point.y, kind: kind))
            }
            return [:]

        case "drag":
            let source = try await resolve(try target(), for: .click, deadline: deadline)
            let destination = try await resolve(try target("to"), for: .any, deadline: deadline)
            try await retrying(until: deadline) { sent in
                let settled = try await driver.helper("settledRect", node: source.backendNodeID, frame: source.frame)
                if settled["moved"]?.bool == true { throw StepFailure("not_actionable", ["reason": "unstable"], retryable: true) }
                let from = try await actionPoint(source, hitTest: true, purpose: .click)
                let to = try await center(destination)
                await emitCursor(from.x, from.y, "drag", label)
                try await mouse("mouseMoved", from.x, from.y, modifiers: modifiers)
                sent = true
                try await mouse("mousePressed", from.x, from.y, modifiers: modifiers)
                for step in 1...6 {
                    let t = Double(step) / 6
                    try await mouse("mouseMoved", from.x + (to.x - from.x) * t, from.y + (to.y - from.y) * t, button: "left", buttons: 1, modifiers: modifiers)
                }
                try await mouse("mouseReleased", to.x, to.y, modifiers: modifiers)
                cue(.pulse(x: to.x, y: to.y, kind: "drag"))
            }
            return [:]

        case "fill":
            guard let text = args["text"]?.string else { throw StepFailure("invalid_argument", ["field": "text", "expected": "a string"]) }
            let node = try await resolve(try target(), for: .fill, deadline: min(deadline, .now + actionTimeout))
            let point = try await actionPoint(node, hitTest: false, purpose: .fill)
            await emitCursor(point.x, point.y, "fill", label)
            for attempt in 0..<2 {
                if isCancelled() { throw ActionCancelled() }
                if attempt == 1 {
                    try await mouse("mousePressed", point.x, point.y)
                    try await mouse("mouseReleased", point.x, point.y)
                }
                guard try await driver.helper("prepareFill", node: node.backendNodeID, frame: node.frame).isNull == false else {
                    throw StepFailure("not_actionable", ["reason": "readonly"])
                }
                if text.isEmpty {
                    try await key("Backspace", modifiers: 0)
                } else {
                    _ = try await driver.call("Input.insertText", ["text": JSON(text)], timeout: .seconds(5))
                }
                for _ in 0..<5 {
                    if isCancelled() { throw ActionCancelled() }
                    let value = try await driver.helper("valueOf", node: node.backendNodeID, frame: node.frame)
                    if value.string == text { return [:] }
                    try await Task.sleep(for: .milliseconds(50))
                    if isCancelled() { throw ActionCancelled() }
                }
            }
            throw StepFailure("not_actionable", ["reason": "value_not_applied", "hint": "use a type step to enter it key by key"])

        case "type":
            guard let text = args["text"]?.string else { throw StepFailure("invalid_argument", ["field": "text", "expected": "a string"]) }
            if args["target"] != nil {
                let node = try await resolve(try target(), for: .fill, deadline: min(deadline, .now + actionTimeout))
                let point = try await actionPoint(node, hitTest: false, purpose: .fill)
                cue(.cursor(x: point.x, y: point.y, kind: "type", label: label))
                _ = try await driver.call("DOM.focus", ["backendNodeId": JSON(node.backendNodeID)], frame: node.frame, timeout: .seconds(3))
            }
            if let rawDelay = args["delayMs"], !rawDelay.isNull, rawDelay.int == nil {
                throw StepFailure("invalid_argument", ["field": "delayMs", "expected": "an integer"])
            }
            let delay = max(0, min(args["delayMs"]?.int ?? 25, 500))
            for character in text {
                if isCancelled() { throw ActionCancelled() }
                if character.isASCII, let definition = Keys.definition(String(character)), !definition.code.isEmpty {
                    try await keyEvent("keyDown", definition, modifiers: 0, text: definition.text)
                    try await keyEvent("keyUp", definition, modifiers: 0, text: nil)
                } else {
                    _ = try await driver.call("Input.insertText", ["text": JSON(String(character))], timeout: .seconds(5))
                }
                if delay > 0 {
                    try await Task.sleep(for: .milliseconds(delay))
                    if isCancelled() { throw ActionCancelled() }
                }
            }
            return [:]

        case "press":
            guard let combo = args["keys"]?.string ?? args["key"]?.string, !combo.isEmpty else {
                throw StepFailure("invalid_argument", ["field": "keys", "expected": "a key or combination such as \"Enter\" or \"Meta+A\""])
            }
            let holdDurationMs = try Self.parseDurationMs(args, default: 0) ?? 0
            if args["target"] != nil {
                let node = try await resolve(try target(), for: .click, deadline: min(deadline, .now + actionTimeout))
                _ = try await driver.call("DOM.focus", ["backendNodeId": JSON(node.backendNodeID)], frame: node.frame, timeout: .seconds(3))
            }
            var parts = combo.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
            if combo.hasSuffix("++") { parts = Array(parts.dropLast(2)) + ["+"] }
            guard let last = parts.last, !last.isEmpty else { throw StepFailure("invalid_argument", ["field": "keys", "expected": "Modifier+Key"]) }
            var mask = 0
            for modifier in parts.dropLast() {
                guard let bit = Keys.modifiers[modifier] else { throw StepFailure("invalid_argument", ["field": "keys", "expected": "modifiers Alt, Control, Meta, Shift"]) }
                mask |= bit
            }
            for modifier in parts.dropLast() {
                if let definition = Keys.definition(Keys.modifiers[modifier] == 4 ? "Meta" : Keys.modifiers[modifier] == 2 ? "Control" : Keys.modifiers[modifier] == 1 ? "Alt" : "Shift") {
                    try await keyEvent("rawKeyDown", definition, modifiers: mask, text: nil)
                }
            }
            try await key(last, modifiers: mask, holdDurationMs: holdDurationMs)
            for modifier in parts.dropLast().reversed() {
                if let definition = Keys.definition(Keys.modifiers[modifier] == 4 ? "Meta" : Keys.modifiers[modifier] == 2 ? "Control" : Keys.modifiers[modifier] == 1 ? "Alt" : "Shift") {
                    try await keyEvent("keyUp", definition, modifiers: 0, text: nil)
                }
            }
            return [:]

        case "select":
            let values = (args["values"]?.array?.compactMap(\.string)) ?? [args["value"]?.string ?? args["label"]?.string].compactMap { $0 }
            guard !values.isEmpty else { throw StepFailure("invalid_argument", ["field": "values", "expected": "option values or labels"]) }
            let node = try await resolve(try target(), for: .select, deadline: min(deadline, .now + actionTimeout))
            let point = try await actionPoint(node, hitTest: false, purpose: .select)
            cue(.cursor(x: point.x, y: point.y, kind: "select", label: label))
            let result = try await driver.helper("selectOptions", node: node.backendNodeID, frame: node.frame, [.array(values.map { JSON.string($0) })])
            if let error = result["error"]?.string {
                var details: [String: JSON] = ["field": "values", "reason": JSON(error)]
                if let available = result["available"] { details["available"] = available }
                throw StepFailure("invalid_argument", details)
            }
            return ["selected": result["selected"] ?? []]

        case "scroll":
            var dy = try Self.optionalFiniteDouble(args["dy"], field: "dy")
            var dx = try Self.optionalFiniteDouble(args["dx"], field: "dx")
            let to: String?
            if let rawTo = args["to"], !rawTo.isNull {
                guard let value = rawTo.string, ["top", "bottom"].contains(value) else {
                    throw StepFailure("invalid_argument", ["field": "to", "expected": "top or bottom"])
                }
                to = value
            } else {
                to = nil
            }
            let view = try await viewport()
            var point = (x: view.width / 2, y: view.height / 2)
            if args["target"] != nil {
                let node = try await resolve(try target(), for: .any, deadline: min(deadline, .now + actionTimeout))
                if let c = try? await center(node), c.x >= 0, c.y >= 0, c.x < view.width, c.y < view.height { point = c }
            }
            if let rawDir = args["direction"], !rawDir.isNull {
                guard let dir = rawDir.string, ["up", "down", "left", "right"].contains(dir) else {
                    throw StepFailure("invalid_argument", ["field": "direction", "expected": "up, down, left or right"])
                }
                let pages = max(0.1, min(try Self.optionalFiniteDouble(args["pages"], field: "pages", default: 1.0), 20.0))
                switch dir {
                case "up": dy = -view.height * pages
                case "down": dy = view.height * pages
                case "left": dx = -view.width * pages
                case "right": dx = view.width * pages
                default: break
                }
            }
            switch to {
            case "top": dy = -1_000_000
            case "bottom": dy = 1_000_000
            default: if dx == 0, dy == 0 { dy = view.height * 0.8 }
            }
            await emitCursor(point.x, point.y, "scroll", label)
            if abs(dy) >= 1_000_000 {
                let metrics = try await driver.call("Page.getLayoutMetrics", timeout: .seconds(5))
                let height = metrics["cssContentSize"]?["height"]?.double ?? view.height
                dy = dy > 0 ? height : -height
            }
            try await wheel(at: point.x, point.y, dx: dx, dy: dy)
            let after = try await driver.call("Page.getLayoutMetrics", timeout: .seconds(5))
            return ["scrollY": JSON(Self.clampedInt(after["cssVisualViewport"]?["pageY"]?.double ?? 0))]

        case "upload":
            guard let files = args["files"]?.array?.compactMap(\.string), !files.isEmpty else {
                throw StepFailure("invalid_argument", ["field": "files", "expected": "workspace file paths"])
            }
            var nodeID: Int?
            var frame = driver.mainFrame?.id ?? ""
            if args["target"] != nil {
                let node = try await resolve(try target(), for: .upload, deadline: min(deadline, .now + actionTimeout))
                nodeID = node.backendNodeID
                frame = node.frame
            } else if case let .fileChooser(backend, _)? = driver.observations(after: observationFloor).last(where: { if case .fileChooser = $0.kind { true } else { false } })?.kind {
                nodeID = backend
            }
            guard let nodeID else { throw StepFailure("invalid_argument", ["field": "target", "expected": "the file input, or an earlier step that opened a file chooser"]) }
            do {
                _ = try await driver.call("DOM.setFileInputFiles", ["files": .array(files.map { JSON.string($0) }), "backendNodeId": JSON(nodeID)], frame: frame, timeout: .seconds(5))
            } catch {
                throw StepFailure("not_actionable", ["reason": "not_file_input"])
            }
            return [:]

        case "dialog":
            guard let dialog = driver.dialog else { throw StepFailure("invalid_argument", ["field": "dialog", "expected": "a dialog step only while a dialog is open"]) }
            if let rawAccept = args["accept"], !rawAccept.isNull, rawAccept.bool == nil {
                throw StepFailure("invalid_argument", ["field": "accept", "expected": "a boolean"])
            }
            let accept = args["accept"]?.bool ?? true
            answerDialog(dialog.id, accept, args["text"]?.string ?? "")
            let until = ContinuousClock.now + .seconds(2)
            while driver.dialog?.id == dialog.id, ContinuousClock.now < until {
                if isCancelled() { throw ActionCancelled() }
                try await Task.sleep(for: .milliseconds(20))
                if isCancelled() { throw ActionCancelled() }
            }
            return ["dialog": ["type": JSON(dialog.type), "accepted": JSON(accept)]]

        case "pointer":
            let action: String
            if let rawAction = args["action"], !rawAction.isNull {
                guard let value = rawAction.string else {
                    throw StepFailure("invalid_argument", ["field": "action", "expected": "move, click, dblclick, down, up, wheel or drag"])
                }
                action = value
            } else {
                action = "click"
            }
            let button: String
            if let rawButton = args["button"], !rawButton.isNull {
                guard let value = rawButton.string, ["left", "middle", "right", "back", "forward"].contains(value) else {
                    throw StepFailure("invalid_argument", ["field": "button", "expected": "left, middle, right, back or forward"])
                }
                button = value
            } else {
                button = "left"
            }
            let holdDurationMs = try Self.parseDurationMs(args, default: 0) ?? 0
            if action == "drag" {
                guard let rawPath = args["path"]?.array, rawPath.count >= 2 else {
                    throw StepFailure("invalid_argument", ["field": "path", "expected": "at least 2 {x, y} points for pointer drag"])
                }
                var points: [(x: Double, y: Double)] = []
                for item in rawPath {
                    let px = try Self.finiteDouble(item["x"], field: "path.x")
                    let py = try Self.finiteDouble(item["y"], field: "path.y")
                    points.append((px, py))
                }
                await emitCursor(points[0].x, points[0].y, "drag", label)
                try await mouse("mouseMoved", points[0].x, points[0].y, modifiers: modifiers)
                try await mouse("mousePressed", points[0].x, points[0].y, button: button, modifiers: modifiers)
                for p in points.dropFirst() {
                    if isCancelled() { throw ActionCancelled() }
                    try await mouse("mouseMoved", p.x, p.y, button: button, buttons: 1, modifiers: modifiers)
                }
                let end = points.last!
                try await mouse("mouseReleased", end.x, end.y, button: button, modifiers: modifiers)
                cue(.pulse(x: end.x, y: end.y, kind: "drag"))
                return [:]
            }
            guard let x = args["x"]?.double, x.isFinite, let y = args["y"]?.double, y.isFinite else {
                throw StepFailure("invalid_argument", ["field": "x,y", "expected": "viewport CSS pixels"])
            }
            let wheelDX = action == "wheel" ? try Self.optionalFiniteDouble(args["dx"], field: "dx") : 0
            let wheelDY = action == "wheel" ? try Self.optionalFiniteDouble(args["dy"], field: "dy") : 0
            await emitCursor(x, y, "pointer", label)
            switch action {
            case "move": try await mouse("mouseMoved", x, y, modifiers: modifiers)
            case "down": try await mouse("mousePressed", x, y, button: button, modifiers: modifiers)
            case "up": try await mouse("mouseReleased", x, y, button: button, modifiers: modifiers)
            case "wheel": try await wheel(at: x, y, dx: wheelDX, dy: wheelDY)
            case "click", "dblclick":
                try await mouse("mouseMoved", x, y, modifiers: modifiers)
                for click in 1...(action == "dblclick" ? 2 : 1) {
                    try await mouse("mousePressed", x, y, button: button, clicks: click, modifiers: modifiers)
                    if holdDurationMs > 0 { try await sleepCancellable(milliseconds: holdDurationMs) }
                    try await mouse("mouseReleased", x, y, button: button, clicks: click, modifiers: modifiers)
                }
                cue(.pulse(x: x, y: y, kind: "click"))
            default:
                throw StepFailure("invalid_argument", ["field": "action", "expected": "move, click, dblclick, down, up, wheel or drag"])
            }
            return [:]

        case "wait":
            return try await wait(args, deadline: deadline)

        default:
            return try await runExtended(kind, args, target: target, label: label, modifiers: modifiers, deadline: deadline)
        }
    }

    /// Waits for an observable condition, never a fixed delay (§7.2.3).
    func wait(_ args: JSON, deadline: ContinuousClock.Instant) async throws -> [String: JSON] {
        if let rawTimeout = args["timeoutMs"], !rawTimeout.isNull, rawTimeout.int == nil {
            throw StepFailure("invalid_argument", ["field": "timeoutMs", "expected": "an integer"])
        }
        let limit = min(deadline, .now + .milliseconds(max(100, min(args["timeoutMs"]?.int ?? 10_000, 60_000))))
        if let event = args["event"]?.string {
            guard event == "download" else {
                throw StepFailure("invalid_argument", ["field": "event", "expected": "download"])
            }
            let requestedSeq = args["afterSeq"]?.int ?? batchStartSeq
            let afterSeq = max(observationFloor, requestedSeq)
            return try await waitForDownloadEvent(timeoutLimit: limit, afterSeq: afterSeq)
        }
        var lastException: String?
        let condition: () async throws -> Bool
        if let raw = args["for"]?.string {
            let locator: Locator
            do { locator = try Locator.parse(raw) } catch { throw StepFailure("invalid_argument", ["field": "for", "expected": JSON(Locator.syntax)]) }
            let wanted = args["state"]?.string ?? "visible"
            guard ["visible", "hidden", "attached", "detached", "enabled"].contains(wanted) else {
                throw StepFailure("invalid_argument", ["field": "state", "expected": "visible, hidden, attached, detached or enabled"])
            }
            condition = {
                let found = (try? await candidates(locator)) ?? []
                switch wanted {
                case "attached": return !found.isEmpty
                case "detached": return found.isEmpty
                default:
                    var states: [JSON] = []
                    for node in found.prefix(20) { states.append(await state(node)) }
                    let visible = states.contains { $0["state"]?.string == "ok" && $0["visible"]?.bool == true }
                    switch wanted {
                    case "hidden": return !visible
                    case "enabled": return states.contains { $0["visible"]?.bool == true && $0["disabled"]?.bool != true }
                    default: return visible
                    }
                }
            }
        } else if let glob = args["url"]?.string {
            let pattern = "^" + NSRegularExpression.escapedPattern(for: glob).replacingOccurrences(of: "\\*\\*", with: ".*")
                .replacingOccurrences(of: "\\*", with: "[^/]*").replacingOccurrences(of: "\\?", with: ".") + "$"
            let regex = try? NSRegularExpression(pattern: pattern)
            condition = {
                let url = driver.mainFrame?.url ?? driver.url
                return regex?.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil || url.hasSuffix(glob)
            }
        } else if let load = args["load"]?.string {
            guard ["domcontentloaded", "load", "networkidle"].contains(load) else {
                throw StepFailure("invalid_argument", ["field": "load", "expected": "domcontentloaded, load or networkidle"])
            }
            condition = { driver.hasReachedLoadState(load) }
        } else if let expression = args["expr"]?.string {
            guard allowExpressions else { throw StepFailure("eval_not_allowed") }
            var trimmed = expression.trimmingCharacters(in: .whitespacesAndNewlines)
            while trimmed.hasSuffix(";") {
                trimmed.removeLast()
                trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !trimmed.isEmpty else {
                throw StepFailure("invalid_argument", ["field": "expr", "expected": "a non-empty JavaScript expression"])
            }
            let wrapped = "(async () => Boolean(await (\n\(trimmed)\n)))()"
            condition = {
                let now = ContinuousClock.now
                let remainingMs: Int
                if now < limit {
                    let diff = limit - now
                    remainingMs = Int(diff.components.seconds * 1000 + diff.components.attoseconds / 1_000_000_000_000_000)
                } else {
                    remainingMs = 200
                }
                let evalMs = max(200, min(5_000, remainingMs))
                let result = try? await driver.call(
                    "Runtime.evaluate",
                    ["expression": JSON(wrapped), "returnByValue": true, "awaitPromise": true, "timeout": JSON(evalMs)],
                    timeout: .milliseconds(evalMs + 1_000)
                )
                refs.invalidateAll()
                if let exception = result?["exceptionDetails"] {
                    let className = exception["exception"]?["className"]?.string ?? ""
                    let description = exception["exception"]?["description"]?.string ?? exception["text"]?.string ?? "Uncaught exception"
                    let summary = String(description.prefix(500))
                    if className == "SyntaxError" || summary.hasPrefix("SyntaxError:") || (exception["text"]?.string?.contains("SyntaxError") == true) {
                        throw StepFailure("invalid_argument", ["field": "expr", "exception": JSON(summary)])
                    }
                    lastException = summary
                    return false
                }
                lastException = nil
                return result?["result"]?["value"]?.bool == true
            }
        } else {
            throw StepFailure("invalid_argument", ["field": "wait", "expected": "one of for, url, load or expr"])
        }
        while true {
            if isCancelled() { throw ActionCancelled() }
            if driver.dialog != nil { throw StepFailure("dialog_open") }
            if try await condition() { return [:] }
            guard ContinuousClock.now < limit else {
                var details: [String: JSON] = ["url": JSON(driver.mainFrame?.url ?? driver.url), "title": JSON(driver.title)]
                if let lastException { details["exception"] = JSON(lastException) }
                throw StepFailure("timeout", details)
            }
            try await Task.sleep(for: .milliseconds(100))
            if isCancelled() { throw ActionCancelled() }
        }
    }

    func key(_ name: String, modifiers: Int, holdDurationMs: Int = 0) async throws {
        guard let definition = Keys.definition(name) else { throw StepFailure("invalid_argument", ["field": "keys", "expected": "a key name such as Enter, Tab, ArrowDown, a"]) }
        let printable = definition.text != nil && modifiers & (1 | 2 | 4) == 0
        let text: String? = printable ? (modifiers & 8 != 0 ? definition.text?.uppercased() : definition.text) : nil
        try await keyEvent(printable ? "keyDown" : "rawKeyDown", definition, modifiers: modifiers, text: text,
                           commands: Keys.commands(key: definition.key, modifiers: modifiers))
        if holdDurationMs > 0 { try await sleepCancellable(milliseconds: holdDurationMs) }
        try await keyEvent("keyUp", definition, modifiers: modifiers, text: nil)
    }

    func keyEvent(_ type: String, _ definition: Keys.Definition, modifiers: Int, text: String?, commands: [String] = []) async throws {
        var params: [String: JSON] = ["type": JSON(type), "key": JSON(definition.key), "code": JSON(definition.code),
                                      "windowsVirtualKeyCode": JSON(definition.keyCode), "modifiers": JSON(modifiers)]
        if let text {
            params["text"] = JSON(text)
            params["unmodifiedText"] = JSON(text)
        }
        if !commands.isEmpty { params["commands"] = .array(commands.map { JSON.string($0) }) }
        _ = try await driver.call("Input.dispatchKeyEvent", .object(params), timeout: .seconds(5))
    }
}
