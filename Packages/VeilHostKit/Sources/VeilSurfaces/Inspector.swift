import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VeilEngine

/// Element inspection result returned to both the agent (`veil_browser_inspect`)
/// and the Mac viewer (`surface.inspect_point`).
public struct InspectedPointElement: Sendable {
    public var role: String
    public var name: String
    public var tagName: String
    public var selector: String
    public var candidates: [String]
    public var visibleText: String
    public var imageURL: String
    public var boxX: Double
    public var boxY: Double
    public var boxWidth: Double
    public var boxHeight: Double
    public var cropPNG: Data?
    public var sourceLocation: String?
}

extension BrowserService {
    func inspectTool(_ thread: ThreadID, _ arguments: JSON) async throws -> BrowserToolResult {
        try await allowRead(thread)
        guard let x = arguments["x"]?.double, x.isFinite, let y = arguments["y"]?.double, y.isFinite else {
            throw StepFailure("invalid_argument", ["field": "x,y", "expected": "finite CSS pixel coordinates"])
        }
        let includeNonInteractable = arguments["includeNonInteractable"]?.bool ?? false
        let annotateScreenshot = arguments["annotateScreenshot"]?.bool ?? false

        let (record, live) = try await target(thread, arguments)
        let startEpoch = await processor.read { $0.browserSpaces[thread]?.epoch } ?? 1

        let elements = try await inspectCoordinates(live: live, x: x, y: y, includeNonInteractable: includeNonInteractable)
        var annotatedImage: Data?
        if annotateScreenshot {
            let shot = try await live.driver.call("Page.captureScreenshot", ["format": "png"], timeout: .seconds(10))
            if let raw = shot["data"]?.string.flatMap({ Data(base64Encoded: $0) }) {
                let boxes = elements.compactMap { entry -> CGRect? in
                    guard let box = entry["boundingBox"]?.object,
                          let bx = box["x"]?.double, let by = box["y"]?.double,
                          let bw = box["width"]?.double, let bh = box["height"]?.double,
                          bw > 0, bh > 0 else { return nil }
                    return CGRect(x: bx, y: by, width: bw, height: bh)
                }
                annotatedImage = Self.annotatePNG(raw, point: CGPoint(x: x, y: y), boxes: boxes, scale: live.size.scale) ?? raw
            }
        }

        try await assertAgentMayReturn(thread)
        if let current = await processor.read({ $0.browserSpaces[thread] }),
           current.epoch != startEpoch || current.controller.isExplicitHuman || current.waitingHandback {
            throw await refuse(thread, "browser.control_taken", current)
        }
        return BrowserToolResult(["ok": true, "page": JSON(record.label ?? ""), "x": JSON(x), "y": JSON(y), "elements": .array(elements)],
                                 image: annotatedImage)
    }

    public func inspectPointForPerson(_ surface: SurfaceID, normalizedX: Double, normalizedY: Double, includeCrop: Bool) async throws -> InspectedPointElement {
        let page = try await ensureLive(surface)
        let size = page.size
        let x = min(max(normalizedX, 0), 1) * Double(size.width)
        let y = min(max(normalizedY, 0), 1) * Double(size.height)
        guard let frame = await committedMainFrame(page) else { throw StepFailure("page_unresponsive") }
        let elements = try await inspectCoordinates(live: page, x: x, y: y, includeNonInteractable: true,
                                                    sourceFrame: frame)
        let primary = elements.first?.object ?? [:]
        let box = primary["boundingBox"]?.object ?? [:]
        let bx = box["x"]?.double ?? max(0, x - 24)
        let by = box["y"]?.double ?? max(0, y - 24)
        let bw = max(1, box["width"]?.double ?? 48)
        let bh = max(1, box["height"]?.double ?? 48)
        let candidates = primary["candidates"]?.array?.compactMap(\.string) ?? []
        var cropPNG: Data?
        if includeCrop {
            let shot = try await page.driver.call("Page.captureScreenshot", ["format": "png"], timeout: .seconds(10))
            if let raw = shot["data"]?.string.flatMap({ Data(base64Encoded: $0) }) {
                cropPNG = Self.cropPNG(raw, rect: CGRect(x: bx, y: by, width: bw, height: bh).insetBy(dx: -8, dy: -8), scale: size.scale)
            }
        }
        var sourceLocation: String?
        if let marker = primary["sourceMarker"]?.string,
           let root = await processor.read({ state in
               state.browserPages[surface]?.threadID.flatMap { state.threads[$0]?.workspace.path }
           }), live(surface) === page, page.driver.mainFrame == frame {
            sourceLocation = BrowserSourceLocation.resolve(marker, workspace: root)
        }
        return InspectedPointElement(
            role: primary["role"]?.string ?? "",
            name: primary["ariaName"]?.string ?? "",
            tagName: primary["tagName"]?.string ?? "",
            selector: candidates.first ?? "",
            candidates: candidates,
            visibleText: primary["visibleText"]?.string ?? "",
            imageURL: primary["imageUrl"]?.string ?? "",
            boxX: bx / Double(max(1, size.width)),
            boxY: by / Double(max(1, size.height)),
            boxWidth: bw / Double(max(1, size.width)),
            boxHeight: bh / Double(max(1, size.height)),
            cropPNG: cropPNG,
            sourceLocation: sourceLocation
        )
    }

    private func inspectCoordinates(live: LivePage, x: Double, y: Double, includeNonInteractable: Bool,
                                    sourceFrame: FrameRecord? = nil) async throws -> [JSON] {
        guard let main = await committedMainFrame(live) else { throw StepFailure("page_unresponsive") }
        let includeSource = sourceFrame == main && BrowserSourceLocation.eligible(main.url)
        let rawItems = try await live.driver.helper("inspectPoint", frame: main.id,
                                                    [JSON(x), JSON(y), JSON(includeNonInteractable), JSON(includeSource)])
        var items = rawItems.array ?? []

        // If top hit is an iframe, inspect inside that child frame and prepend frame=... selector candidates.
        if let firstObj = items.first?.object, firstObj["isIframe"]?.bool == true,
           let box = firstObj["boundingBox"]?.object,
           let ix = box["x"]?.double, let iy = box["y"]?.double {
            let localX = x - ix
            let localY = y - iy
            let frameCss = firstObj["candidates"]?.array?.first(where: { $0.string?.hasPrefix("css=") == true })?.string
            let framePrefix = frameCss.map { String($0.dropFirst(4)) } ?? (firstObj["iframeName"]?.string.flatMap { $0.isEmpty ? nil : $0 }) ?? (firstObj["iframeSrc"]?.string ?? "")
            for frame in live.driver.framesInSearchOrder where frame.id != main.id {
                if let src = firstObj["iframeSrc"]?.string, !src.isEmpty, !frame.url.contains(src), !src.contains(frame.url) {
                    continue
                }
                let childSource = includeSource && BrowserSourceLocation.eligible(frame.url)
                if let childRaw = try? await live.driver.helper("inspectPoint", frame: frame.id,
                                                               [JSON(localX), JSON(localY), JSON(includeNonInteractable), JSON(childSource)]),
                   live.driver.frame(frame.id) == frame, var childItems = childRaw.array, !childItems.isEmpty {
                    childItems = childItems.map { item in
                        var obj = item.object ?? [:]
                        if let boxObj = obj["boundingBox"]?.object,
                           let cx = boxObj["x"]?.double, let cy = boxObj["y"]?.double,
                           let cw = boxObj["width"]?.double, let ch = boxObj["height"]?.double {
                            obj["boundingBox"] = ["x": JSON(cx + ix), "y": JSON(cy + iy), "width": JSON(cw), "height": JSON(ch)]
                        }
                        if !framePrefix.isEmpty, let cands = obj["candidates"]?.array?.compactMap(\.string) {
                            obj["candidates"] = .array(cands.map { JSON.string("frame=\(framePrefix) >> \($0)") })
                        }
                        return .object(obj)
                    }
                    items = childItems + items
                    break
                }
            }
        }

        // Attach a ref if DOM.getNodeForLocation resolves the hit coordinate.
        if !items.isEmpty,
           let loc = try? await live.driver.call("DOM.getNodeForLocation", ["x": JSON(Int(x.rounded())), "y": JSON(Int(y.rounded())), "includeUserAgentShadowDOM": false], timeout: .seconds(2)),
           let backendID = loc["backendNodeId"]?.int {
            let frameID = loc["frameId"]?.string ?? main.id
            let loader = live.driver.frame(frameID)?.loader ?? main.loader
            let ref = live.refs.ref(for: NodeKey(frame: frameID, loader: loader, backendNodeID: backendID))
            var firstObj = items[0].object ?? [:]
            firstObj["ref"] = JSON("@\(ref)")
            items[0] = .object(firstObj)
        }
        return items
    }

    static func annotatePNG(_ pngData: Data, point: CGPoint, boxes: [CGRect], scale: Double) -> Data? {
        guard let provider = CGDataProvider(data: pngData as CFData),
              let image = CGImage(pngDataProviderSource: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            return nil
        }
        let width = image.width
        let height = image.height
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let pxScale = CGFloat(max(1.0, scale))

        for (index, box) in boxes.prefix(3).enumerated() {
            let rect = CGRect(
                x: box.minX * pxScale,
                y: CGFloat(height) - box.maxY * pxScale,
                width: box.width * pxScale,
                height: box.height * pxScale
            )
            ctx.setStrokeColor(index == 0 ? CGColor(red: 0.96, green: 0.25, blue: 0.25, alpha: 0.95) : CGColor(red: 0.2, green: 0.55, blue: 0.95, alpha: 0.7))
            ctx.setLineWidth(index == 0 ? 3.0 : 1.5)
            ctx.stroke(rect)
            if index == 0 {
                ctx.setFillColor(CGColor(red: 0.96, green: 0.25, blue: 0.25, alpha: 0.14))
                ctx.fill(rect)
            }
        }

        let px = CGFloat(point.x) * pxScale
        let py = CGFloat(height) - CGFloat(point.y) * pxScale
        ctx.setStrokeColor(CGColor(red: 0.96, green: 0.25, blue: 0.25, alpha: 1))
        ctx.setLineWidth(2.0)
        ctx.move(to: CGPoint(x: px - 10 * pxScale, y: py))
        ctx.addLine(to: CGPoint(x: px + 10 * pxScale, y: py))
        ctx.move(to: CGPoint(x: px, y: py - 10 * pxScale))
        ctx.addLine(to: CGPoint(x: px, y: py + 10 * pxScale))
        ctx.strokePath()

        guard let outImage = ctx.makeImage() else { return nil }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, outImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutable as Data
    }

    static func cropPNG(_ pngData: Data, rect: CGRect, scale: Double) -> Data? {
        guard let provider = CGDataProvider(data: pngData as CFData),
              let image = CGImage(pngDataProviderSource: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            return nil
        }
        let pxScale = CGFloat(max(1.0, scale))
        let imageRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let scaled = CGRect(
            x: rect.minX * pxScale,
            y: rect.minY * pxScale,
            width: rect.width * pxScale,
            height: rect.height * pxScale
        ).integral.intersection(imageRect)
        guard !scaled.isEmpty, scaled.width >= 2, scaled.height >= 2, let cropped = image.cropping(to: scaled) else { return nil }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cropped, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutable as Data
    }
}
