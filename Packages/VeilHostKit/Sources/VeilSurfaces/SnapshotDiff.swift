import Foundation
import VeilEngine

/// A single rendered line in a semantic snapshot, paired with a stable identity key
/// for incremental diffing across actions.
public struct SnapshotLine: Sendable, Equatable {
    public var depth: Int
    public var key: String
    public var text: String

    public init(depth: Int, key: String, text: String) {
        self.depth = depth
        self.key = key
        self.text = text
    }

    var rendered: String { String(repeating: "  ", count: depth) + text }
}

/// Cached full snapshot per page used to compute compact incremental diffs (§7.2.2).
public struct SnapshotRecord: Sendable {
    public var epoch: UInt64
    public var documentKey: String
    public var scope: SnapshotScope
    public var detail: SnapshotDetail
    public var lines: [SnapshotLine]
    public var fullText: String

    public init(epoch: UInt64, documentKey: String, scope: SnapshotScope, detail: SnapshotDetail, lines: [SnapshotLine], fullText: String) {
        self.epoch = epoch
        self.documentKey = documentKey
        self.scope = scope
        self.detail = detail
        self.lines = lines
        self.fullText = fullText
    }
}

enum SnapshotDiff {
    struct RenderResult {
        var text: String
        var isDiff: Bool
        var unchanged: Bool
    }

    /// Produces a compact diff against `previous` when the document, scope, detail, and
    /// epoch still match and the diff is meaningfully shorter than the full snapshot.
    static func render(previous: SnapshotRecord?, current: SnapshotRecord, header: String) -> RenderResult {
        guard let previous,
              previous.epoch == current.epoch,
              previous.documentKey == current.documentKey,
              previous.scope == current.scope,
              previous.detail == current.detail else {
            return RenderResult(text: current.fullText, isDiff: false, unchanged: false)
        }
        if previous.lines == current.lines {
            return RenderResult(text: "\(header)\n(unchanged)", isDiff: true, unchanged: true)
        }

        var prevPositions: [String: [Int]] = [:]
        for (index, line) in previous.lines.enumerated() {
            prevPositions[line.key, default: []].append(index)
        }
        var nextMatchOffset: [String: Int] = [:]
        var matches: [(currIdx: Int, prevIdx: Int)] = []
        matches.reserveCapacity(min(previous.lines.count, current.lines.count))
        for (currIdx, line) in current.lines.enumerated() {
            guard let list = prevPositions[line.key] else { continue }
            let cursor = nextMatchOffset[line.key, default: 0]
            guard cursor < list.count else { continue }
            nextMatchOffset[line.key] = cursor + 1
            matches.append((currIdx, list[cursor]))
        }

        // Longest strictly increasing subsequence of `prevIdx` gives an order-preserving anchor backbone.
        var tails: [Int] = []
        var parent = [Int](repeating: -1, count: matches.count)
        for i in matches.indices {
            let val = matches[i].prevIdx
            var lo = 0
            var hi = tails.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if matches[tails[mid]].prevIdx < val {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            if lo > 0 { parent[i] = tails[lo - 1] }
            if lo == tails.count {
                tails.append(i)
            } else {
                tails[lo] = i
            }
        }
        var anchors: [(prevIdx: Int, currIdx: Int)] = []
        if var idx = tails.last {
            while idx >= 0 {
                anchors.append((matches[idx].prevIdx, matches[idx].currIdx))
                idx = parent[idx]
            }
            anchors.reverse()
        }
        anchors.append((previous.lines.count, current.lines.count))

        var emitted: [String] = []
        var prevCursor = 0
        var currCursor = 0
        for anchor in anchors {
            while prevCursor < anchor.prevIdx {
                let old = previous.lines[prevCursor]
                emitted.append("\(String(repeating: "  ", count: old.depth))- \(old.text)")
                prevCursor += 1
            }
            while currCursor < anchor.currIdx {
                let added = current.lines[currCursor]
                emitted.append("\(String(repeating: "  ", count: added.depth))+ \(added.text)")
                currCursor += 1
            }
            if anchor.prevIdx < previous.lines.count {
                let old = previous.lines[anchor.prevIdx]
                let now = current.lines[anchor.currIdx]
                if old.text != now.text || old.depth != now.depth {
                    emitted.append("\(String(repeating: "  ", count: now.depth))~ \(now.text)")
                }
                prevCursor += 1
                currCursor += 1
            }
        }

        if emitted.isEmpty {
            return RenderResult(text: current.fullText, isDiff: false, unchanged: false)
        }

        let body = emitted.joined(separator: "\n")
        let diffText = "\(header) [diff]\n\(body)"
        if diffText.count * 100 >= current.fullText.count * 85 {
            return RenderResult(text: current.fullText, isDiff: false, unchanged: false)
        }
        return RenderResult(text: diffText, isDiff: true, unchanged: false)
    }
}

extension BrowserService {
    func snapshotRendered(_ thread: ThreadID, page: BrowserPageRecord, live: LivePage, options: SnapshotOptions, epoch: UInt64,
                          diff: Bool) async throws -> (text: String, isDiff: Bool, unchanged: Bool) {
        let (initialSpace, turn) = await processor.read { ($0.browserSpaces[thread], $0.threads[thread]?.activeTurnID) }
        if let initialSpace {
            if initialSpace.lifecycle == .ended, let ended = initialSpace.endedTurnID, ended == turn {
                throw await refuse(thread, "browser.space_ended", initialSpace)
            }
            if initialSpace.controller.isExplicitHuman || initialSpace.waitingHandback {
                throw await refuse(thread, "browser.control_taken", initialSpace)
            }
        }
        let startEpoch = initialSpace?.epoch ?? epoch
        guard await committedMainFrame(live) != nil else { throw StepFailure("page_unresponsive") }
        let builder = SnapshotBuilder(driver: live.driver, refs: live.refs, options: options)
        let body: SnapshotBody
        do {
            body = try await withThrowingTaskGroup(of: SnapshotBody.self) { group in
                group.addTask {
                    var local = builder
                    return try await local.build()
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(5))
                    throw StepFailure("page_unresponsive")
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
        } catch let error as CDPError where error == .dialogOpen {
            throw StepFailure("dialog_open", live.driver.dialog.map { ["type": JSON($0.type), "message": JSON($0.message)] } ?? [:])
        }
        if let current = await processor.read({ $0.browserSpaces[thread] }),
           current.epoch != startEpoch || current.controller.isExplicitHuman || current.waitingHandback {
            throw await refuse(thread, "browser.control_taken", current)
        }
        let fresh = await processor.read { $0.browserPages[page.id] } ?? page
        let head = await header(thread, page: fresh, epoch: epoch)
        let fullText = head + "\n" + body.text
        let record = SnapshotRecord(epoch: epoch, documentKey: body.documentKey, scope: options.scope, detail: options.detail,
                                    lines: body.lines, fullText: fullText)
        let previous = live.state.withLock { state -> SnapshotRecord? in
            defer { state.lastSnapshot = record }
            return state.lastSnapshot
        }
        if diff {
            let rendered = SnapshotDiff.render(previous: previous, current: record, header: head)
            return (rendered.text, rendered.isDiff, rendered.unchanged)
        }
        return (fullText, false, false)
    }

    func captureViewportPNG(live: LivePage) async throws -> Data {
        let metrics = try await live.driver.call("Page.getLayoutMetrics", timeout: .seconds(5))
        let viewport = metrics["cssVisualViewport"]
        let scale = 1 / live.size.scale
        let params: [String: JSON] = [
            "format": "png",
            "clip": [
                "x": viewport?["pageX"] ?? 0,
                "y": viewport?["pageY"] ?? 0,
                "width": viewport?["clientWidth"] ?? 1280,
                "height": viewport?["clientHeight"] ?? 800,
                "scale": JSON(scale),
            ],
        ]
        let result = try await live.driver.call("Page.captureScreenshot", .object(params), timeout: .seconds(15))
        guard let data = result["data"]?.string.flatMap({ Data(base64Encoded: $0) }) else {
            throw StepFailure("page_unresponsive")
        }
        return data
    }
}

