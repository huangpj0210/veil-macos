import CoreGraphics
import Foundation

public enum SnapshotScope: String, Sendable, CaseIterable { case viewport, page, subtree }
public enum SnapshotDetail: String, Sendable, CaseIterable { case full, interactive }

public struct SnapshotOptions: Sendable {
    public var scope: SnapshotScope = .viewport
    public var detail: SnapshotDetail = .full
    public var maxChars = 12_000
    /// For `subtree`: the root node.
    public var root: NodeKey?

    public init(scope: SnapshotScope = .viewport, detail: SnapshotDetail = .full, maxChars: Int = 12_000, root: NodeKey? = nil) {
        self.scope = scope
        self.detail = detail
        self.maxChars = maxChars
        self.root = root
    }
}

/// The body of a semantic snapshot (§6.2.2), without the header the task space adds.
public struct SnapshotBody: Sendable {
    public var text: String
    public var omittedLines: Int
    public var scrollY: Double
    public var viewportHeight: Double
    public var contentHeight: Double
    public var lines: [SnapshotLine] = []
    public var documentKey: String = ""
}

/// Builds the semantic snapshot from the accessibility tree (roles, names,
/// states, values, computed by the engine) joined with DOMSnapshot geometry
/// (visibility, viewport), per frame (architecture §10.4, design §6.2.1).
struct SnapshotBuilder: Sendable {
    let driver: PageDriver
    let refs: RefRegistry

    static let interactiveRoles: Set<String> = [
        "link", "button", "textbox", "searchbox", "combobox", "checkbox", "radio", "switch", "slider", "spinbutton", "option",
        "menuitem", "menuitemcheckbox", "menuitemradio", "tab", "treeitem", "listbox", "iframe", "gridcell", "columnheader",
    ]
    /// Containers that get a ref so they can root a subtree snapshot.
    static let rootRoles: Set<String> = ["form", "list", "table", "dialog", "alertdialog", "grid", "tree", "menu", "tablist", "radiogroup"]
    /// Wrappers with no meaning of their own: dropped, children promoted.
    static let transparentRoles: Set<String> = ["generic", "none", "presentation", "LayoutTable", "LayoutTableRow", "LayoutTableCell",
                                                "Section", "Pre", "Div", "Ruby", "abbr", "strong", "emphasis", "code", "mark", "time",
                                                "superscript", "subscript", "deletion", "insertion", "LabelText", "Legend", "Unknown"]
    static let textRoles: Set<String> = ["StaticText"]
    static let skippedRoles: Set<String> = ["InlineTextBox", "LineBreak", "ListMarker"]
    static let sensitiveAutocomplete: Set<String> = ["one-time-code", "cc-number", "cc-csc", "cc-exp", "cc-exp-month", "cc-exp-year", "current-password", "new-password"]

    struct Layout {
        var rect: CGRect
        var visible: Bool
        var pointerEvents: Bool
        var positioned: Bool
        var paintOrder: Int
        var attributes: [String: String]
        var parent: Int?
        var index: Int
        var clickable: Bool
        var precomputedCovered: Bool? = nil
    }

    /// Geometry for one frame's document, in page coordinates of the top document.
    struct FrameLayout {
        var nodes: [Int: Layout] = [:]          // backend node id -> layout
        var byIndex: [Int: Int] = [:]           // node index -> backend node id
        var parentByIndex: [Int: Int] = [:]     // node index -> parent node index
        var positioned: [Layout] = []
    }

    struct AXNode {
        var id: String
        var role: String
        var name: String
        var ignored: Bool
        var properties: [String: JSON]
        var value: String?
        var children: [String]
        var backend: Int?
    }

    struct Line {
        var depth: Int
        var text: String
        var role: String
        var isText: Bool
    }

    var options: SnapshotOptions
    var viewport = CGRect.zero
    /// DOMSnapshot reports device pixels; everything else here is CSS pixels.
    var pixelRatio = 1.0
    var layouts: [String: FrameLayout] = [:]
    var pageOrigin = ""

    init(driver: PageDriver, refs: RefRegistry, options: SnapshotOptions) {
        self.driver = driver
        self.refs = refs
        self.options = options
    }

    // MARK: Gathering

    mutating func build() async throws -> SnapshotBody {
        let metrics = try await driver.call("Page.getLayoutMetrics", timeout: .seconds(5))
        let visual = metrics["cssVisualViewport"]
        viewport = CGRect(x: visual?["pageX"]?.double ?? 0, y: visual?["pageY"]?.double ?? 0,
                          width: visual?["clientWidth"]?.double ?? 0, height: visual?["clientHeight"]?.double ?? 0)
        let contentHeight = metrics["cssContentSize"]?["height"]?.double ?? viewport.height
        if let device = metrics["visualViewport"]?["clientWidth"]?.double, viewport.width > 0, device > 0 { pixelRatio = max(1, device / viewport.width) }
        if let url = URL(string: driver.url), let host = url.host { pageOrigin = "\(url.scheme ?? "http")://\(host)\(url.port.map { ":\($0)" } ?? "")" }

        let frames = driver.framesInSearchOrder
        guard let main = driver.mainFrame else { throw CDPError.closed }

        var axByFrame: [String: [String: AXNode]] = [:]
        var rootByFrame: [String: String] = [:]
        // Which frame each iframe element shows.
        var childFrame: [Int: String] = [:]
        var frameOwnerByID: [String: Int] = [:]
        for frame in frames where frame.id != main.id {
            guard let parent = frame.parent,
                  let owner = try? await driver.call("DOM.getFrameOwner", ["frameId": JSON(frame.id)], frame: parent, timeout: .seconds(3)),
                  let node = owner["backendNodeId"]?.int else { continue }
            childFrame[node] = frame.id
            frameOwnerByID[frame.id] = node
        }

        var usedFastViewport = false
        if options.scope == .viewport {
            let mainClip = CGRect(x: -1, y: -1, width: viewport.width + 2, height: viewport.height + 2)
            usedFastViewport = try await absorbViewportFast(
                frame: main.id,
                base: (viewport.minX, viewport.minY),
                clip: mainClip,
                threshold: 400,
                axByFrame: &axByFrame,
                rootByFrame: &rootByFrame
            )
            if usedFastViewport {
                var frameBase: [String: (x: Double, y: Double)] = [main.id: (0, 0)]
                var pending = frames.filter { $0.id != main.id }
                var progressed = true
                while progressed, !pending.isEmpty {
                    progressed = false
                    var remaining: [FrameRecord] = []
                    for frame in pending {
                        guard let parent = frame.parent,
                              let ownerBackend = frameOwnerByID[frame.id],
                              let parentBase = frameBase[parent] else {
                            remaining.append(frame)
                            continue
                        }
                        progressed = true
                        guard let ownerLayout = layouts[parent]?.nodes[ownerBackend],
                              ownerLayout.visible,
                              ownerLayout.rect.intersects(viewport.insetBy(dx: -1, dy: -1)) else {
                            continue
                        }
                        let childBase: (x: Double, y: Double)
                        if frame.session != nil {
                            let offset = await driver.offset(of: frame.id)
                            childBase = (offset.x + viewport.minX, offset.y + viewport.minY)
                        } else {
                            _ = parentBase
                            childBase = (ownerLayout.rect.minX, ownerLayout.rect.minY)
                        }
                        frameBase[frame.id] = childBase
                        let childClip = CGRect(
                            x: viewport.minX - childBase.x - 1,
                            y: viewport.minY - childBase.y - 1,
                            width: viewport.width + 2,
                            height: viewport.height + 2
                        )
                        _ = try? await absorbViewportFast(
                            frame: frame.id,
                            base: childBase,
                            clip: childClip,
                            threshold: -1,
                            axByFrame: &axByFrame,
                            rootByFrame: &rootByFrame
                        )
                    }
                    pending = remaining
                }
            }
        }

        if !usedFastViewport {
            // One DOMSnapshot per session: the page's covers every same-process frame.
            var sessions: [String?: [FrameRecord]] = [:]
            for frame in frames { sessions[frame.session, default: []].append(frame) }
            for (session, members) in sessions {
                let anchor = members.first { frame in
                    frame.session == nil ? frame.id == main.id : !members.contains(where: { other in other.id == frame.parent })
                } ?? members[0]
                var base = (x: 0.0, y: 0.0)
                if session != nil {
                    let offset = await driver.offset(of: anchor.id)
                    base = (offset.x + viewport.minX, offset.y + viewport.minY)
                }
                try await absorbSnapshot(frame: anchor.id, base: base)
            }

            for frame in frames {
                let params: JSON = frame.session == nil && frame.id != main.id ? ["frameId": JSON(frame.id)] : [:]
                guard let tree = try? await driver.call("Accessibility.getFullAXTree", params, frame: frame.id, timeout: .seconds(5)) else { continue }
                var nodes: [String: AXNode] = [:]
                var root: String?
                for raw in tree["nodes"]?.array ?? [] {
                    guard let node = Self.parseAXNode(raw) else { continue }
                    nodes[node.id] = node
                    if root == nil, raw["parentId"] == nil { root = node.id }
                }
                axByFrame[frame.id] = nodes
                if let root { rootByFrame[frame.id] = root }
            }
        }

        var emitter = Emitter(builder: self, axByFrame: axByFrame, rootByFrame: rootByFrame, childFrame: childFrame)
        var lines: [Line] = []
        if options.scope == .subtree, let root = options.root {
            if let start = axByFrame[root.frame]?.values.first(where: { $0.backend == root.backendNodeID }) {
                lines = emitter.emit(start.id, frame: root.frame, depth: 0)
            }
        } else if let root = rootByFrame[main.id] {
            lines = emitter.emit(root, frame: main.id, depth: 0)
        }
        lines = Self.mergeText(lines)
        if options.scope == .page { lines = Self.collapseRuns(lines) }

        var output: [String] = []
        var structuredLines: [SnapshotLine] = []
        var siblingCounts: [String: Int] = [:]
        var used = 0
        var omitted = 0
        for (index, line) in lines.enumerated() {
            let rendered = String(repeating: "  ", count: line.depth) + line.text
            if used + rendered.count + 1 > options.maxChars {
                omitted = lines.count - index
                break
            }
            output.append(rendered)
            let baseKey: String
            if let refRange = line.text.range(of: #"\[@(\d+)"#, options: .regularExpression) {
                baseKey = String(line.text[refRange].dropFirst())
            } else {
                let rawKey = "\(line.depth):\(line.role):\(line.text.prefix(48))"
                let count = siblingCounts[rawKey, default: 0]
                siblingCounts[rawKey] = count + 1
                baseKey = "\(rawKey)#\(count)"
            }
            structuredLines.append(SnapshotLine(depth: line.depth, key: baseKey, text: line.text))
            used += rendered.count + 1
        }
        if omitted > 0 { output.append("[\(omitted) more lines omitted to stay within \(options.maxChars) characters; snapshot a subtree with scope=subtree and a ref]") }
        if options.scope == .viewport {
            let below = contentHeight - (viewport.minY + viewport.height)
            if viewport.minY > 1 || below > 1 {
                var parts: [String] = []
                if viewport.minY > 1 { parts.append("more above: \(Int(viewport.minY)) px") }
                if below > 1 { parts.append("more below: \(Int(below)) px") }
                output.append("[\(parts.joined(separator: ", ")); viewport \(Int(viewport.height)) of \(Int(contentHeight)) px, scrollY \(Int(viewport.minY)). Scroll, or snapshot with scope=page]")
            }
        }
        return SnapshotBody(text: output.joined(separator: "\n"), omittedLines: omitted, scrollY: viewport.minY, viewportHeight: viewport.height,
                            contentHeight: contentHeight, lines: structuredLines, documentKey: "\(main.id):\(main.loader)")
    }

    private static func parseAXNode(_ raw: JSON) -> AXNode? {
        guard let id = raw["nodeId"]?.string else { return nil }
        var properties: [String: JSON] = [:]
        for property in raw["properties"]?.array ?? [] {
            if let name = property["name"]?.string { properties[name] = property["value"]?["value"] ?? .null }
        }
        return AXNode(
            id: id,
            role: raw["role"]?["value"]?.string ?? "",
            name: raw["name"]?["value"]?.string ?? "",
            ignored: raw["ignored"]?.bool ?? false,
            properties: properties,
            value: raw["value"]?["value"].flatMap { $0.string ?? ($0.double.map { String(format: "%g", $0) }) },
            children: raw["childIds"]?.array?.compactMap(\.string) ?? [],
            backend: raw["backendDOMNodeId"]?.int
        )
    }

    private mutating func absorbViewportFast(
        frame: String,
        base: (x: Double, y: Double),
        clip: CGRect,
        threshold: Int,
        axByFrame: inout [String: [String: AXNode]],
        rootByFrame: inout [String: String]
    ) async throws -> Bool {
        let includeText = options.detail == .full
        let scanOpts: JSON = [
            "threshold": JSON(threshold),
            "maxChars": JSON(options.maxChars),
            "includeText": JSON(includeText),
            "clipLeft": JSON(clip.minX),
            "clipTop": JSON(clip.minY),
            "clipRight": JSON(clip.maxX),
            "clipBottom": JSON(clip.maxY),
            "baseX": JSON(base.x),
            "baseY": JSON(base.y),
        ]
        guard let scan = try? await driver.helper("viewportScan", frame: frame, [scanOpts], timeout: .seconds(5)),
              scan["fast"]?.bool == true,
              let token = scan["token"]?.int else {
            return false
        }
        let groupName = "veil-vp-\(token)"
        var axEnabled = false
        func cleanup() async {
            _ = try? await driver.helper("releaseViewportScan", frame: frame, [JSON(token)], timeout: .seconds(2))
            _ = try? await driver.call("Runtime.releaseObjectGroup", ["objectGroup": JSON(groupName)], frame: frame, timeout: .seconds(2))
            if axEnabled {
                _ = try? await driver.call("Accessibility.disable", frame: frame, timeout: .seconds(2))
            }
        }
        do {
            let items = scan["items"]?.array ?? []
            let texts = scan["texts"]?.array ?? []
            _ = try await driver.call("Accessibility.enable", frame: frame, timeout: .seconds(5))
            axEnabled = true
            let context = try await driver.world(frame: frame)
            let nodesRes = try await driver.call("Runtime.callFunctionOn", [
                "functionDeclaration": "function(t) { return globalThis.__veil.takeViewportNodes(t); }",
                "executionContextId": JSON(context),
                "arguments": [["value": JSON(token)]],
                "objectGroup": JSON(groupName),
            ], frame: frame, timeout: .seconds(5))
            guard let arrayID = nodesRes["result"]?["objectId"]?.string else {
                await cleanup()
                return false
            }
            let props = try await driver.call("Runtime.getProperties", [
                "objectId": JSON(arrayID),
                "ownProperties": true,
            ], frame: frame, timeout: .seconds(5))
            var indexedObjects: [(Int, String)] = []
            for prop in props["result"]?.array ?? [] {
                guard let name = prop["name"]?.string,
                      let idx = Int(name),
                      let objID = prop["value"]?["objectId"]?.string else { continue }
                indexedObjects.append((idx, objID))
            }
            indexedObjects.sort { $0.0 < $1.0 }

            var axResults: [(Int, [JSON])] = []
            axResults.reserveCapacity(indexedObjects.count)
            let batchSize = 24
            var offset = 0
            while offset < indexedObjects.count {
                let end = min(indexedObjects.count, offset + batchSize)
                let slice = indexedObjects[offset..<end]
                try await withThrowingTaskGroup(of: (Int, [JSON])?.self) { group in
                    for (idx, objID) in slice {
                        group.addTask { [driver] in
                            let res = try? await driver.call("Accessibility.getAXNodeAndAncestors", [
                                "objectId": JSON(objID),
                            ], frame: frame, timeout: .seconds(5))
                            guard let nodes = res?["nodes"]?.array else { return nil }
                            return (idx, nodes)
                        }
                    }
                    for try await pair in group {
                        if let pair { axResults.append(pair) }
                    }
                }
                offset = end
            }

            var frameLayout = layouts[frame] ?? FrameLayout()
            var axNodes = axByFrame[frame] ?? [:]
            var root = rootByFrame[frame]
            for (idx, rawNodes) in axResults {
                var parsedChain: [AXNode] = []
                parsedChain.reserveCapacity(rawNodes.count)
                for raw in rawNodes {
                    guard let node = Self.parseAXNode(raw) else { continue }
                    parsedChain.append(node)
                    if axNodes[node.id] == nil || (axNodes[node.id]?.backend == nil && node.backend != nil) {
                        axNodes[node.id] = node
                    }
                    if root == nil, raw["parentId"] == nil {
                        root = node.id
                    }
                }
                guard let selfNode = parsedChain.first, let backend = selfNode.backend else { continue }
                if idx < items.count {
                    let item = items[idx]
                    if frameLayout.nodes[backend] == nil {
                        let rectObj = item["rect"]
                        let rect = CGRect(
                            x: rectObj?["x"]?.double ?? 0,
                            y: rectObj?["y"]?.double ?? 0,
                            width: rectObj?["width"]?.double ?? 0,
                            height: rectObj?["height"]?.double ?? 0
                        )
                        var attrs: [String: String] = [:]
                        for (k, v) in item["attrs"]?.object ?? [:] {
                            if let s = v.string { attrs[k] = s }
                        }
                        frameLayout.nodes[backend] = Layout(
                            rect: rect,
                            visible: item["visible"]?.bool ?? true,
                            pointerEvents: item["pointerEvents"]?.bool ?? true,
                            positioned: item["positioned"]?.bool ?? false,
                            paintOrder: 0,
                            attributes: attrs,
                            parent: nil,
                            index: idx,
                            clickable: item["clickable"]?.bool ?? false,
                            precomputedCovered: item["covered"]?.bool
                        )
                    }
                } else {
                    let textIdx = idx - items.count
                    if texts.indices.contains(textIdx) {
                        let t = texts[textIdx]
                        let rectObj = t["rect"]
                        let rect = CGRect(
                            x: rectObj?["x"]?.double ?? 0,
                            y: rectObj?["y"]?.double ?? 0,
                            width: rectObj?["width"]?.double ?? 0,
                            height: rectObj?["height"]?.double ?? 0
                        )
                        frameLayout.nodes[backend] = Layout(
                            rect: rect,
                            visible: true,
                            pointerEvents: true,
                            positioned: false,
                            paintOrder: 0,
                            attributes: [:],
                            parent: nil,
                            index: idx,
                            clickable: false,
                            precomputedCovered: false
                        )
                    }
                }
            }
            layouts[frame] = frameLayout
            axByFrame[frame] = axNodes
            if let root { rootByFrame[frame] = root }
            await cleanup()
            return root != nil
        } catch {
            await cleanup()
            return false
        }
    }

    private mutating func absorbSnapshot(frame: String, base: (x: Double, y: Double)) async throws {
        let snapshot = try await driver.call("DOMSnapshot.captureSnapshot", [
            "computedStyles": ["visibility", "display", "pointer-events", "position"], "includeDOMRects": true, "includePaintOrder": true,
        ], frame: frame, timeout: .seconds(5))
        let strings = snapshot["strings"]?.array?.map { $0.string ?? "" } ?? []
        func string(_ value: JSON?) -> String { value?.int.flatMap { strings.indices.contains($0) ? strings[$0] : nil } ?? "" }
        let documents = snapshot["documents"]?.array ?? []
        var offsets: [Int: (x: Double, y: Double)] = [0: base]
        for (index, document) in documents.enumerated() {
            let frameID = string(document["frameId"])
            let origin = offsets[index] ?? base
            let scrollX = (document["scrollOffsetX"]?.double ?? 0) / pixelRatio, scrollY = (document["scrollOffsetY"]?.double ?? 0) / pixelRatio
            let nodes = document["nodes"]
            let backend = nodes?["backendNodeId"]?.array?.compactMap(\.int) ?? []
            let parents = nodes?["parentIndex"]?.array?.compactMap(\.int) ?? []
            let attributes = nodes?["attributes"]?.array ?? []
            var clickable = Set<Int>()
            for item in nodes?["isClickable"]?["index"]?.array ?? [] { if let i = item.int { clickable.insert(i) } }
            var contentDocuments: [Int: Int] = [:]
            if let rare = nodes?["contentDocumentIndex"], let idx = rare["index"]?.array, let values = rare["value"]?.array {
                for (i, v) in zip(idx, values) { if let i = i.int, let v = v.int { contentDocuments[i] = v } }
            }
            var layout = layouts[frameID] ?? FrameLayout()
            for (nodeIdx, parentIdx) in parents.enumerated() where parentIdx >= 0 {
                layout.parentByIndex[nodeIdx] = parentIdx
            }
            let layoutTree = document["layout"]
            let nodeIndex = layoutTree?["nodeIndex"]?.array?.compactMap(\.int) ?? []
            let bounds = layoutTree?["bounds"]?.array ?? []
            let styles = layoutTree?["styles"]?.array ?? []
            let paint = layoutTree?["paintOrders"]?.array?.compactMap(\.int) ?? []
            var childDocsInDocument: [Int] = []
            for (row, index) in nodeIndex.enumerated() where backend.indices.contains(index) {
                let box = (bounds.indices.contains(row) ? bounds[row].array?.compactMap(\.double) ?? [] : []).map { $0 / pixelRatio }
                guard box.count == 4 else { continue }
                let style = styles.indices.contains(row) ? styles[row].array?.map { string($0) } ?? [] : []
                let rect = CGRect(x: origin.x + box[0], y: origin.y + box[1], width: box[2], height: box[3])
                var attrs: [String: String] = [:]
                if attributes.indices.contains(index), let pairs = attributes[index].array {
                    var i = 0
                    while i + 1 < pairs.count {
                        let key = string(pairs[i])
                        if ["href", "target", "data-testid", "type", "autocomplete", "placeholder", "contenteditable", "multiple"].contains(key) {
                            attrs[key] = string(pairs[i + 1])
                        }
                        i += 2
                    }
                }
                let entry = Layout(rect: rect, visible: (style.first ?? "visible") != "hidden" && (style.dropFirst().first ?? "") != "none",
                                   pointerEvents: style.count > 2 ? style[2] != "none" : true,
                                   positioned: style.count > 3 ? ["absolute", "fixed", "sticky"].contains(style[3]) : false,
                                   paintOrder: paint.indices.contains(row) ? paint[row] : 0, attributes: attrs,
                                   parent: parents.indices.contains(index) ? parents[index] : nil, index: index,
                                   clickable: clickable.contains(index))
                // One element can own several layout rows (anonymous boxes, text runs): merge them.
                if var existing = layout.nodes[backend[index]] {
                    if existing.rect.isEmpty { existing.rect = rect } else if !rect.isEmpty { existing.rect = existing.rect.union(rect) }
                    existing.visible = existing.visible || entry.visible
                    layout.nodes[backend[index]] = existing
                    continue
                }
                layout.nodes[backend[index]] = entry
                layout.byIndex[index] = backend[index]
                if entry.positioned, entry.visible, entry.pointerEvents { layout.positioned.append(entry) }
                if let child = contentDocuments[index] {
                    offsets[child] = (Double(rect.minX), Double(rect.minY))
                    childDocsInDocument.append(child)
                }
            }
            // A child document's own coordinates include its scroll position.
            if index > 0, scrollX != 0 || scrollY != 0 {
                for (key, var value) in layout.nodes where value.index >= 0 {
                    value.rect = value.rect.offsetBy(dx: -scrollX, dy: -scrollY)
                    layout.nodes[key] = value
                }
                for i in layout.positioned.indices {
                    layout.positioned[i].rect = layout.positioned[i].rect.offsetBy(dx: -scrollX, dy: -scrollY)
                }
                for child in childDocsInDocument {
                    if let current = offsets[child] {
                        offsets[child] = (current.x - scrollX, current.y - scrollY)
                    }
                }
            }
            layouts[frameID] = layout
        }
    }

    // MARK: Text passes

    /// Joins consecutive text lines at the same depth; caps each at 200 characters.
    static func mergeText(_ lines: [Line]) -> [Line] {
        var output: [Line] = []
        for line in lines {
            if line.isText, let last = output.last, last.isText, last.depth == line.depth {
                let a = textContent(last.text), b = textContent(line.text)
                output[output.count - 1].text = "text " + quote(a + " " + b)
            } else {
                output.append(line)
            }
        }
        return output.map { line in
            guard line.isText else { return line }
            var copy = line
            copy.text = "text " + quote(textContent(line.text))
            return copy
        }
    }

    static func textContent(_ line: String) -> String {
        guard line.hasPrefix("text \""), line.hasSuffix("\"") else { return line }
        // Reverse quote()'s escaping with a left-to-right scan: sequential
        // replaces cannot tell an escaped backslash apart from an escaped newline.
        let body = String(line.dropFirst(6).dropLast())
        var out = ""
        var i = body.startIndex
        while i < body.endIndex {
            if body[i] == "\\", let next = body.index(i, offsetBy: 1, limitedBy: body.endIndex), next < body.endIndex {
                switch body[next] {
                case "n": out.append("\n")
                case "\"": out.append("\"")
                case "\\": out.append("\\")
                default:
                    out.append(body[i])
                    out.append(body[next])
                }
                i = body.index(after: next)
            } else {
                out.append(body[i])
                i = body.index(after: i)
            }
        }
        return out
    }

    /// In page scope, long runs of same-role siblings keep the first 20 and the last 2 (§6.2.3).
    static func collapseRuns(_ lines: [Line]) -> [Line] {
        var output: [Line] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            // Collect siblings: same depth and role, each with its subtree.
            var groups: [[Line]] = []
            var cursor = index
            while cursor < lines.count, lines[cursor].depth == line.depth, lines[cursor].role == line.role, !line.isText {
                var group = [lines[cursor]]
                var next = cursor + 1
                while next < lines.count, lines[next].depth > line.depth { group.append(lines[next]); next += 1 }
                groups.append(group)
                cursor = next
            }
            if groups.count > 30 {
                for group in groups.prefix(20) { output.append(contentsOf: group) }
                output.append(Line(depth: line.depth, text: "… \(groups.count - 22) more \(line.role)", role: "omitted", isText: false))
                for group in groups.suffix(2) { output.append(contentsOf: group) }
                index = cursor
            } else {
                output.append(line)
                index += 1
            }
        }
        return output
    }

    private static func control(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0...31, 127...159, 0x2028...0x202E, 0x2066...0x2069: true
        default: false
        }
    }

    static func quote(_ value: String) -> String {
        // Escape one scalar at a time, including CRLF graphemes. Do not
        // truncate an escape sequence or let a trailing slash eat the quote.
        var text = ""
        var count = 0
        var omitted = 0
        for scalar in value.unicodeScalars {
            if omitted > 0 || count >= 200 { omitted += 1; continue }
            let piece: String = switch scalar {
            case "\\": "\\\\"
            case "\"": "\\\""
            case "\n": "\\n"
            case "\r": "\\r"
            case "\t": "\\t"
            default: control(scalar) ? String(format: "\\u%04X", scalar.value) : String(scalar)
            }
            count += piece.unicodeScalars.count
            if count > 200 { omitted += 1 } else { text += piece }
        }
        if omitted > 0 { text += "… (\(omitted) more characters)" }
        return "\"" + text + "\""
    }

    /// Bare when clean, quoted when the value carries whitespace, quotes or
    /// backslashes: unquoted emission would let a page inject extra tokens or
    /// even whole fake lines (attribute values may contain raw newlines) into
    /// the agent-facing snapshot stream.
    static func quoteIfNeeded(_ value: String) -> String {
        let needsQuoting = value.contains(where: { character in
            // Commas and brackets are attribute-list structure: unquoted they let a
            // page forge extra attributes (even fake @refs) inside the bracketed list.
            character.isWhitespace || character == "\"" || character == "\\"
                || character == "," || character == "[" || character == "]"
                || character.unicodeScalars.contains(where: control)
        })
        return needsQuoting ? quote(value) : value
    }

    static func role(_ raw: String) -> String {
        switch raw {
        case "RootWebArea", "WebArea": "root"
        case "StaticText": "text"
        case "Iframe", "IframePresentational": "iframe"
        case "image", "img", "graphics-document", "graphics-symbol": "image"
        case "DescriptionList": "list"
        case "LabelText": "label"
        default: raw.prefix(1).lowercased() + raw.dropFirst()
        }
    }
}

/// Walks the accessibility trees and renders lines (§6.2.2, §6.2.3).
struct Emitter {
    let builder: SnapshotBuilder
    let axByFrame: [String: [String: SnapshotBuilder.AXNode]]
    let rootByFrame: [String: String]
    let childFrame: [Int: String]
    var visitedFrames: Set<String> = []

    init(builder: SnapshotBuilder, axByFrame: [String: [String: SnapshotBuilder.AXNode]], rootByFrame: [String: String], childFrame: [Int: String]) {
        self.builder = builder
        self.axByFrame = axByFrame
        self.rootByFrame = rootByFrame
        self.childFrame = childFrame
    }

    func layout(_ node: SnapshotBuilder.AXNode, frame: String) -> SnapshotBuilder.Layout? {
        node.backend.flatMap { builder.layouts[frame]?.nodes[$0] }
    }

    func inScope(_ layout: SnapshotBuilder.Layout?) -> Bool {
        guard let layout else { return false }
        guard layout.visible, layout.rect.width > 0 || layout.rect.height > 0 else { return false }
        switch builder.options.scope {
        case .viewport: return layout.rect.intersects(builder.viewport.insetBy(dx: -1, dy: -1))
        case .page, .subtree: return true
        }
    }

    mutating func emit(_ id: String, frame: String, depth: Int) -> [SnapshotBuilder.Line] {
        guard let node = axByFrame[frame]?[id] else { return [] }
        let raw = node.role
        if SnapshotBuilder.skippedRoles.contains(raw) { return [] }
        let layout = layout(node, frame: frame)

        if raw == "StaticText" {
            let text = node.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, builder.options.detail == .full, inScope(layout) else { return [] }
            return [.init(depth: depth, text: "text " + SnapshotBuilder.quote(text), role: "text", isText: true)]
        }

        let role = SnapshotBuilder.role(raw)
        let editable = node.properties["editable"]?.string.map { $0 != "" } ?? false
        let focusable = node.properties["focusable"]?.bool ?? false
        let clickable = layout?.clickable ?? false
        let interactive = SnapshotBuilder.interactiveRoles.contains(role) || editable
            || (focusable && SnapshotBuilder.transparentRoles.contains(raw) && clickable)
            || (clickable && raw == "generic" && !node.name.isEmpty)
        let rootContainer = SnapshotBuilder.rootRoles.contains(role)
        let transparent = node.ignored || (SnapshotBuilder.transparentRoles.contains(raw) && !interactive && node.name.isEmpty)
            || (raw == "generic" && !interactive) || (raw == "group" && node.name.isEmpty) || (raw == "paragraph" && false)

        var children: [SnapshotBuilder.Line] = []
        let childDepth = transparent ? depth : depth + 1
        if role == "iframe", let backend = node.backend, let child = childFrame[backend], let root = rootByFrame[child], !visitedFrames.contains(child) {
            visitedFrames.insert(child)
            if let rootNode = axByFrame[child]?[root] {
                for grandchild in rootNode.children { children += emit(grandchild, frame: child, depth: childDepth) }
            }
        } else {
            for child in node.children { children += emit(child, frame: frame, depth: childDepth) }
        }
        if transparent { return children }

        let selfVisible = inScope(layout) || role == "root"
        if !selfVisible && children.isEmpty { return [] }
        if builder.options.detail == .interactive && !interactive && !rootContainer && role != "root" && role != "iframe" {
            return children.map { var line = $0; line.depth = max(depth, line.depth - 1); return line }
        }

        var name = node.name.trimmingCharacters(in: .whitespacesAndNewlines)
        // A lone text child that repeats the name folds into this line.
        if children.count == 1, children[0].isText, children[0].depth == depth + 1 {
            let text = SnapshotBuilder.textContent(children[0].text)
            if name.isEmpty || name == text { name = text; children = [] }
        } else if !children.isEmpty, children.allSatisfy({ $0.isText && $0.depth == depth + 1 }), ["heading", "paragraph", "listitem", "cell", "label", "status", "alert"].contains(role) {
            let text = children.map { SnapshotBuilder.textContent($0.text) }.joined(separator: " ")
            if name.isEmpty || name == text { name = text; children = [] }
        }
        if role == "root", children.isEmpty, !selfVisible { return [] }

        var attributes: [String] = []
        if interactive || rootContainer, let backend = node.backend, let document = builder.driver.frame(frame)?.loader {
            attributes.append("@\(builder.refs.ref(for: NodeKey(frame: frame, loader: document, backendNodeID: backend)))")
        }
        attributes += states(node, role: role, layout: layout, frame: frame)

        var line = role
        if !name.isEmpty, role != "root" || depth == 0 { line += " " + SnapshotBuilder.quote(name) }
        if role == "root", depth == 0 { line = "root" }
        if !attributes.isEmpty { line += " [" + attributes.joined(separator: ", ") + "]" }
        return [.init(depth: depth, text: line, role: role, isText: false)] + children
    }

    func states(_ node: SnapshotBuilder.AXNode, role: String, layout: SnapshotBuilder.Layout?, frame: String) -> [String] {
        var out: [String] = []
        let p = node.properties
        if role == "heading", let level = p["level"]?.int { out.append("level=\(level)") }
        switch p["checked"]?.string ?? p["checked"]?.bool.map({ $0 ? "true" : "false" }) {
        case "true": out.append("checked")
        case "mixed": out.append("mixed")
        default: break
        }
        if p["disabled"]?.bool == true { out.append("disabled") }
        if let expanded = p["expanded"]?.bool { out.append(expanded ? "expanded" : "collapsed") }
        if p["selected"]?.bool == true, ["option", "tab", "treeitem", "row", "gridcell"].contains(role) { out.append("selected") }
        switch p["pressed"]?.string ?? p["pressed"]?.bool.map({ $0 ? "true" : "false" }) {
        case "true": out.append("pressed")
        case "mixed": out.append("mixed")
        default: break
        }
        if p["required"]?.bool == true { out.append("required") }
        if let invalid = p["invalid"]?.string, invalid != "false" { out.append("invalid") }
        let attrs = layout?.attributes ?? [:]
        let textLike = ["textbox", "searchbox", "combobox", "spinbutton"].contains(role)
        if textLike, p["readonly"]?.bool == true { out.append("readonly") }
        if p["focused"]?.bool == true { out.append("focused") }
        if p["multiline"]?.bool == true { out.append("multiline") }
        let type = attrs["type"]?.lowercased() ?? ""
        let password = type == "password"
        if password { out.append("password") }
        if type == "file" { out.append("file") }
        let autocompleteTokens = (attrs["autocomplete"] ?? "")
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        let sensitive = password || autocompleteTokens.contains(where: { SnapshotBuilder.sensitiveAutocomplete.contains($0) })
        if textLike || ["slider", "spinbutton"].contains(role) || p["editable"] != nil {
            if let value = node.value, !value.isEmpty {
                out.append("value=" + (sensitive ? "•••" : SnapshotBuilder.quote(value)))
            } else if let placeholder = attrs["placeholder"], !placeholder.isEmpty, placeholder != node.name {
                out.append("placeholder=" + SnapshotBuilder.quote(placeholder))
            }
        }
        if role == "link" {
            var href = attrs["href"] ?? p["url"]?.string ?? ""
            if !builder.pageOrigin.isEmpty, href.hasPrefix(builder.pageOrigin) { href = String(href.dropFirst(builder.pageOrigin.count)) }
            if let absolute = URL(string: href, relativeTo: URL(string: builder.driver.url)), href.hasPrefix("/") == false, !href.isEmpty,
               absolute.absoluteString.hasPrefix(builder.pageOrigin), !builder.pageOrigin.isEmpty {
                href = String(absolute.absoluteString.dropFirst(builder.pageOrigin.count))
            }
            if !href.isEmpty {
                let clipped = href.count > 120 ? String(href.prefix(120)) + "…" : href
                out.append("href=" + SnapshotBuilder.quoteIfNeeded(clipped))
            }
            if attrs["target"] == "_blank" { out.append("newtab") }
        }
        if let testID = attrs["data-testid"], !testID.isEmpty { out.append("testid=" + SnapshotBuilder.quoteIfNeeded(testID)) }
        if let layout, covered(layout, frame: frame) { out.append("covered") }
        return out
    }

    /// A conservative hint from paint order: a later-painted, positioned box that
    /// is neither an ancestor nor a descendant sits over the node's center.
    func covered(_ target: SnapshotBuilder.Layout, frame: String) -> Bool {
        if let precomputed = target.precomputedCovered { return precomputed }
        guard builder.options.scope != .page, let frameLayout = builder.layouts[frame], target.rect.width > 0 else { return false }
        let center = CGPoint(x: target.rect.midX, y: target.rect.midY)
        let viewportArea = builder.viewport.width * builder.viewport.height
        func ancestors(_ index: Int) -> Set<Int> {
            var result = Set<Int>()
            var cursor: Int? = index
            while let current = cursor, result.insert(current).inserted {
                if let parent = frameLayout.parentByIndex[current] {
                    cursor = parent
                } else if let backend = frameLayout.byIndex[current], let node = frameLayout.nodes[backend] {
                    cursor = node.parent
                } else {
                    break
                }
            }
            return result
        }
        let targetAncestors = ancestors(target.index)
        for other in frameLayout.positioned where other.paintOrder > target.paintOrder && other.rect.contains(center) {
            guard other.rect.width * other.rect.height < viewportArea * 0.8 else { continue }
            if targetAncestors.contains(other.index) { continue }
            if ancestors(other.index).contains(target.index) { continue }
            return true
        }
        return false
    }
}
