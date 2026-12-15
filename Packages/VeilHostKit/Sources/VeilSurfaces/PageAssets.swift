import Foundation
import VeilEngine

/// Cached page asset inventory (`veil_browser_assets` list/bundle).
public struct PageAssetInventory: Sendable {
    public struct Asset: Sendable {
        public var id: String
        public var kind: String
        public var name: String
        public var url: String
        public var sources: [String]
    }

    public struct InlineSVG: Sendable {
        public var id: String
        public var name: String
        public var markup: String
    }

    public var id: String
    public var pageURL: String
    public var assets: [Asset]
    public var inlineSVGs: [InlineSVG]
}

extension BrowserService {
    func assetsTool(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        let action = arguments["action"]?.string ?? "list"
        guard ["list", "bundle"].contains(action) else {
            throw StepFailure("invalid_argument", ["field": "action", "expected": "list or bundle"])
        }

        if action == "list" {
            try await allowRead(thread)
            let (record, live) = try await target(thread, arguments)
            let startEpoch = await processor.read { $0.browserSpaces[thread]?.epoch } ?? 1
            let inventory = try await collectAssets(live: live)

            try await assertAgentMayReturn(thread)
            if let current = await processor.read({ $0.browserSpaces[thread] }),
               current.epoch != startEpoch || current.controller.isExplicitHuman || current.waitingHandback {
                throw await refuse(thread, "browser.control_taken", current)
            }
            return BrowserToolResult(formatInventoryJSON(inventory, pageLabel: record.label ?? ""))
        }

        // Bundle exports selected assets to the thread's isolated artifact directory.
        _ = try await acquire(thread, deadline: .now + .seconds(60))
        let (record, live) = try await target(thread, arguments)
        let inventory: PageAssetInventory
        if let requestedID = arguments["inventoryId"]?.string,
           let cached = live.state.withLock({ $0.assetInventory }),
           cached.id == requestedID {
            inventory = cached.result
        } else {
            inventory = try await collectAssets(live: live)
        }

        let selectedIDs = arguments["assetIds"]?.array.map { Set($0.compactMap(\.string)) }
        let selectedKinds = arguments["kinds"]?.array.map { Set($0.compactMap(\.string)) }
        let includeSVGs = arguments["includeInlineSvgs"]?.bool ?? true
        let maxBytes = max(65_536, min(arguments["maxBytes"]?.int ?? (20 * 1024 * 1024), 50 * 1024 * 1024))

        let bundleDir = (threadDownloadsDirectory(thread) as NSString).appendingPathComponent("assets-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(atPath: bundleDir, withIntermediateDirectories: true)

        do {
            var totalBytes = 0
            var downloaded: [JSON] = []
            var failures: [JSON] = []
            let started = ContinuousClock.now

            func ensureActiveAgent() async throws {
                if state.withLock({ $0.cancelled.contains(thread) }) || Task.isCancelled {
                    throw ActionCancelled()
                }
                try await assertAgentMayReturn(thread, requireAgent: true)
            }

            if includeSVGs {
                for svg in inventory.inlineSVGs {
                    try await ensureActiveAgent()
                    if let ids = selectedIDs, !ids.contains(svg.id) { continue }
                    if let kinds = selectedKinds, !kinds.contains("svg") && !kinds.contains("image") { continue }
                    let data = Data(svg.markup.utf8)
                    guard totalBytes + data.count <= maxBytes else {
                        failures.append(["id": JSON(svg.id), "name": JSON(svg.name), "reason": "max_bytes_exceeded"])
                        continue
                    }
                    let fileName = ActionRunner.sanitizedFileName("\(svg.id)-\(svg.name).svg")
                    let dest = ActionRunner.uniquePath(directory: bundleDir, fileName: fileName)
                    try data.write(to: URL(fileURLWithPath: dest), options: .atomic)
                    totalBytes += data.count
                    downloaded.append(["id": JSON(svg.id), "kind": "svg", "name": JSON(svg.name), "path": JSON(dest), "bytes": JSON(data.count)])
                }
            }

            for asset in inventory.assets {
                try await ensureActiveAgent()
                if let ids = selectedIDs, !ids.contains(asset.id) { continue }
                if let kinds = selectedKinds, !kinds.contains(asset.kind) { continue }
                do {
                    let data: Data
                    let contentType: String?
                    if asset.url.hasPrefix("data:") {
                        let saved = try ActionRunner.saveDataURL(asset.url, into: bundleDir)
                        guard totalBytes + saved.bytes <= maxBytes else {
                            try? FileManager.default.removeItem(atPath: saved.path)
                            failures.append(["id": JSON(asset.id), "name": JSON(asset.name), "url": JSON(asset.url), "reason": "max_bytes_exceeded"])
                            continue
                        }
                        totalBytes += saved.bytes
                        downloaded.append(["id": JSON(asset.id), "kind": JSON(asset.kind), "name": JSON(asset.name), "path": JSON(saved.path), "url": JSON("data:..."), "bytes": JSON(saved.bytes)])
                        continue
                    }
                    guard let parsed = URL(string: asset.url), let scheme = parsed.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
                        failures.append(["id": JSON(asset.id), "name": JSON(asset.name), "url": JSON(asset.url), "reason": "unsupported_scheme"])
                        continue
                    }
                    try await checkSite(asset.url, thread: thread)
                    try await ensureActiveAgent()
                    let remaining = max(1, maxBytes - totalBytes)
                    let (fetched, resp) = try await ActionRunner.fetchValidatedData(
                        from: parsed,
                        timeoutSeconds: 15,
                        maxBytes: remaining,
                        validateURL: { redirectURL in try await self.checkSite(redirectURL, thread: thread) }
                    )
                    guard totalBytes + fetched.count <= maxBytes else {
                        failures.append(["id": JSON(asset.id), "name": JSON(asset.name), "url": JSON(asset.url), "reason": "max_bytes_exceeded"])
                        continue
                    }
                    data = fetched
                    contentType = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type")
                    let baseName = ActionRunner.sanitizedFileName(asset.name.isEmpty ? "\(asset.id).bin" : "\(asset.id)-\(asset.name)")
                    let dest = ActionRunner.uniquePath(directory: bundleDir, fileName: baseName)
                    try data.write(to: URL(fileURLWithPath: dest), options: .atomic)
                    totalBytes += data.count
                    var item: [String: JSON] = [
                        "id": JSON(asset.id),
                        "kind": JSON(asset.kind),
                        "name": JSON(asset.name),
                        "path": JSON(dest),
                        "url": JSON(asset.url),
                        "bytes": JSON(data.count),
                    ]
                    if let contentType { item["contentType"] = JSON(contentType) }
                    downloaded.append(.object(item))
                } catch is ActionCancelled {
                    throw ActionCancelled()
                } catch let refusal as Refusal {
                    throw refusal
                } catch let failure as StepFailure {
                    let reason = failure.details["status"]?.int.map { "http_\($0)" } ?? failure.code
                    failures.append(["id": JSON(asset.id), "name": JSON(asset.name), "url": JSON(asset.url), "reason": JSON(reason)])
                } catch {
                    failures.append(["id": JSON(asset.id), "name": JSON(asset.name), "url": JSON(asset.url), "reason": "fetch_failed"])
                }
            }

            try await ensureActiveAgent()
            let elapsedMs = Self.millis(since: started)
            let manifest: JSON = [
                "inventoryId": JSON(inventory.id),
                "page": JSON(record.label ?? ""),
                "pageUrl": JSON(inventory.pageURL),
                "directoryPath": JSON(bundleDir),
                "downloaded": .array(downloaded),
                "failures": .array(failures),
                "summary": [
                    "downloadedCount": JSON(downloaded.count),
                    "failedCount": JSON(failures.count),
                    "totalBytes": JSON(totalBytes),
                    "elapsedMs": JSON(elapsedMs),
                ],
            ]
            let manifestPath = (bundleDir as NSString).appendingPathComponent("manifest.json")
            try manifest.data().write(to: URL(fileURLWithPath: manifestPath), options: .atomic)

            try await assertAgentMayReturn(thread, requireAgent: true)
            var out = manifest.object ?? [:]
            out["ok"] = true
            out["manifestPath"] = JSON(manifestPath)
            return BrowserToolResult(.object(out))
        } catch {
            try? FileManager.default.removeItem(atPath: bundleDir)
            throw error
        }
    }

    private func collectAssets(live: LivePage) async throws -> PageAssetInventory {
        guard let main = await committedMainFrame(live) else { throw StepFailure("page_unresponsive") }
        let raw = try await live.driver.helper("collectPageAssets", frame: main.id, [])
        let pageURL = raw["pageUrl"]?.string ?? live.driver.url
        let assets: [PageAssetInventory.Asset] = (raw["assets"]?.array ?? []).enumerated().map { index, item in
            PageAssetInventory.Asset(
                id: "a\(index + 1)",
                kind: item["kind"]?.string ?? "other",
                name: item["name"]?.string ?? "",
                url: item["url"]?.string ?? "",
                sources: item["sources"]?.array?.compactMap(\.string) ?? []
            )
        }
        let svgs: [PageAssetInventory.InlineSVG] = (raw["inlineSvgs"]?.array ?? []).enumerated().map { index, item in
            PageAssetInventory.InlineSVG(
                id: "svg\(index + 1)",
                name: item["name"]?.string ?? "svg-\(index + 1)",
                markup: item["markup"]?.string ?? ""
            )
        }
        let inventory = PageAssetInventory(id: UUID().uuidString, pageURL: pageURL, assets: assets, inlineSVGs: svgs)
        live.state.withLock { $0.assetInventory = (inventory.id, inventory) }
        return inventory
    }

    private func formatInventoryJSON(_ inventory: PageAssetInventory, pageLabel: String) -> JSON {
        var byKind: [String: Int] = [:]
        for asset in inventory.assets { byKind[asset.kind, default: 0] += 1 }
        return [
            "ok": true,
            "page": JSON(pageLabel),
            "inventoryId": JSON(inventory.id),
            "pageUrl": JSON(inventory.pageURL),
            "summary": [
                "totalCount": JSON(inventory.assets.count),
                "inlineSvgCount": JSON(inventory.inlineSVGs.count),
                "byKind": .object(byKind.mapValues { JSON($0) }),
            ],
            "assets": .array(inventory.assets.map { asset in
                [
                    "id": JSON(asset.id),
                    "kind": JSON(asset.kind),
                    "name": JSON(asset.name),
                    "url": JSON(asset.url),
                    "sources": .array(asset.sources.map { JSON.string($0) }),
                ]
            }),
            "inlineSvgs": .array(inventory.inlineSVGs.map { svg in
                ["id": JSON(svg.id), "name": JSON(svg.name), "bytes": JSON(svg.markup.utf8.count)]
            }),
        ]
    }
}
