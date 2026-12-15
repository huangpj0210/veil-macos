import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

/// Workspace image format detection and display metadata for `FilesPanel` (WS-11).
enum WorkspaceImageKind {
    static let rasterExtensions: Set<String> = [
        "png", "jpg", "jpeg", "jpe", "jfif", "gif", "webp",
        "bmp", "tif", "tiff", "heic", "heif", "avif", "ico", "icns",
    ]

    static func isRasterImagePath(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return !ext.isEmpty && rasterExtensions.contains(ext)
    }

    static func isImagePath(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ext == "svg" || (!ext.isEmpty && rasterExtensions.contains(ext))
    }

    static func formatLabel(mediaType: String, path: String) -> String {
        switch mediaType.lowercased() {
        case "image/png": return "PNG"
        case "image/jpeg": return "JPEG"
        case "image/gif": return "GIF"
        case "image/webp": return "WebP"
        case "image/svg+xml": return "SVG"
        case "image/bmp": return "BMP"
        case "image/tiff": return "TIFF"
        case "image/heic": return "HEIC"
        case "image/heif": return "HEIF"
        case "image/avif": return "AVIF"
        case "image/x-icon": return "ICO"
        case "image/icns": return "ICNS"
        default:
            let ext = (path as NSString).pathExtension.uppercased()
            return ext.isEmpty ? "IMAGE" : ext
        }
    }
}

extension VPFileReadResponse {
    var isImageFile: Bool {
        mediaType.hasPrefix("image/")
    }

    var isSVGImage: Bool {
        mediaType == "image/svg+xml"
    }
}

/// Decoded image representation cached by `FilesPanel` so zooming and panning
/// never re-parse image bytes during gestures.
struct DecodedFileImage {
    /// Pixel-count ceiling for viewer decode: generous for real photos while a
    /// decompression bomb (huge solid-color PNG) never reaches the renderer.
    static let maxImagePixels = 100_000_000

    let image: NSImage
    let pixelDimensions: (width: Int, height: Int)?
    let vectorDimensions: (width: Int, height: Int)?
    let displaySize: CGSize
    let isVector: Bool

    static func decode(from file: VPFileReadResponse, svgTextOverride: String? = nil) -> DecodedFileImage? {
        let rawData: Data
        if file.isSVGImage {
            let source = svgTextOverride ?? file.content
            guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            rawData = Data(source.utf8)
        } else if file.isImageFile {
            guard !file.data.isEmpty else { return nil }
            rawData = file.data
        } else {
            return nil
        }

        guard let nsImage = NSImage(data: rawData) else { return nil }
        let bestPixelRep = nsImage.representations
            .filter { $0.pixelsWide > 0 && $0.pixelsHigh > 0 }
            .max { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }

        let pixelDims = bestPixelRep.map { (width: $0.pixelsWide, height: $0.pixelsHigh) }
        // Compressed input is already capped host-side, but a small PNG can still
        // decompress to gigabytes of pixels; refuse before rendering ever tries.
        if let pixelDims, pixelDims.width * pixelDims.height > Self.maxImagePixels {
            return nil
        }
        let display: CGSize
        if nsImage.size.width > 0, nsImage.size.height > 0 {
            display = nsImage.size
        } else if let pixelDims {
            display = CGSize(width: pixelDims.width, height: pixelDims.height)
        } else {
            return nil
        }

        let isVector = file.isSVGImage || pixelDims == nil
        let vectorDims: (width: Int, height: Int)? = pixelDims == nil
            ? (width: max(1, Int(display.width.rounded())), height: max(1, Int(display.height.rounded())))
            : nil

        return DecodedFileImage(
            image: nsImage,
            pixelDimensions: pixelDims,
            vectorDimensions: vectorDims,
            displaySize: display,
            isVector: isVector
        )
    }
}

enum FileImageZoomMode: Equatable {
    case fit
    case scale(CGFloat)

    static let minScale: CGFloat = 0.10
    static let maxScale: CGFloat = 8.00
    static let stops: [CGFloat] = [0.10, 0.25, 0.33, 0.50, 0.67, 0.75, 1.00, 1.25, 1.50, 2.00, 3.00, 4.00, 6.00, 8.00]

    var isFit: Bool {
        if case .fit = self { return true }
        return false
    }

    static func clamp(_ raw: CGFloat) -> CGFloat {
        min(max(raw, minScale), maxScale)
    }

    static func fitScale(displaySize: CGSize, viewportSize: CGSize) -> CGFloat {
        guard displaySize.width > 0, displaySize.height > 0,
              viewportSize.width > 0, viewportSize.height > 0 else {
            return 1.0
        }
        let availWidth = max(32, viewportSize.width - 32)
        let availHeight = max(32, viewportSize.height - 32)
        return clamp(min(1.0, min(availWidth / displaySize.width, availHeight / displaySize.height)))
    }

    func effectiveScale(displaySize: CGSize, viewportSize: CGSize) -> CGFloat {
        switch self {
        case .fit:
            Self.fitScale(displaySize: displaySize, viewportSize: viewportSize)
        case let .scale(custom):
            Self.clamp(custom)
        }
    }

    mutating func stepIn(currentEffective: CGFloat) {
        let next = Self.stops.first { $0 > currentEffective + 0.01 } ?? Self.maxScale
        self = .scale(next)
    }

    mutating func stepOut(currentEffective: CGFloat) {
        let previous = Self.stops.last { $0 < currentEffective - 0.01 } ?? Self.minScale
        self = .scale(previous)
    }
}

/// Scrollable, pinch-zoomable image canvas with a subtle transparency checkerboard.
struct FileImagePreviewCanvas: View {
    let decoded: DecodedFileImage
    @Binding var zoom: FileImageZoomMode
    @Binding var viewportSize: CGSize
    let canOpenExternally: Bool
    let onCopyImage: () -> Void
    let onOpenExternally: () -> Void
    let onRevealInFinder: () -> Void
    let onCopyPath: () -> Void

    @State private var pinchBaseScale: CGFloat?

    var body: some View {
        GeometryReader { proxy in
            let viewport = proxy.size
            let scale = zoom.effectiveScale(displaySize: decoded.displaySize, viewportSize: viewport)
            let renderedWidth = max(1, decoded.displaySize.width * scale)
            let renderedHeight = max(1, decoded.displaySize.height * scale)
            let crispPixels = !decoded.isVector && scale >= 3.0
                && (decoded.pixelDimensions?.width ?? Int.max) <= 128
                && (decoded.pixelDimensions?.height ?? Int.max) <= 128

            ScrollView([.horizontal, .vertical]) {
                ZStack {
                    ImageCheckerboardBackdrop()
                        .frame(width: renderedWidth, height: renderedHeight)
                    Image(nsImage: decoded.image)
                        .resizable()
                        .interpolation(crispPixels ? .none : .high)
                        .frame(width: renderedWidth, height: renderedHeight)
                }
                .overlay {
                    Rectangle()
                        .strokeBorder(VeilTheme.border.opacity(0.45), lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
                .padding(16)
                .frame(minWidth: viewport.width, minHeight: viewport.height)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    if zoom.isFit {
                        zoom = .scale(1.0)
                    } else {
                        zoom = .fit
                    }
                }
            }
            .gesture(
                MagnifyGesture()
                    .onChanged { value in
                        let base = pinchBaseScale ?? zoom.effectiveScale(displaySize: decoded.displaySize, viewportSize: viewport)
                        if pinchBaseScale == nil {
                            pinchBaseScale = base
                        }
                        zoom = .scale(FileImageZoomMode.clamp(base * value.magnification))
                    }
                    .onEnded { _ in
                        pinchBaseScale = nil
                    }
            )
            .contextMenu {
                Button("inspector.files.copy_image", action: onCopyImage)
                Divider()
                Button("inspector.files.image.fit") { zoom = .fit }
                Button("inspector.files.image.actual_size") { zoom = .scale(1.0) }
                Divider()
                if canOpenExternally {
                    Button("inspector.files.open", action: onOpenExternally)
                    Button("inspector.files.reveal", action: onRevealInFinder)
                }
                Button("inspector.files.copy_path", action: onCopyPath)
            }
            .onAppear { viewportSize = viewport }
            .onChange(of: viewport) { _, updated in viewportSize = updated }
        }
        .background(VeilTheme.background)
        .accessibilityIdentifier("inspector.files.image_preview")
    }
}

/// Compact zoom bar placed in the `FilesPanel` footer when previewing an image.
struct FileImageZoomControls: View {
    let displaySize: CGSize
    let viewportSize: CGSize
    @Binding var zoom: FileImageZoomMode

    private var effectiveScale: CGFloat {
        zoom.effectiveScale(displaySize: displaySize, viewportSize: viewportSize)
    }

    private var percentText: String {
        "\(Int((effectiveScale * 100).rounded()))%"
    }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                zoom.stepOut(currentEffective: effectiveScale)
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 20, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(VeilTheme.secondaryText)
            .disabled(effectiveScale <= FileImageZoomMode.minScale + 0.005)
            .help(Text("inspector.files.image.zoom_out"))
            .accessibilityLabel(Text("inspector.files.image.zoom_out"))

            Button {
                zoom = .scale(1.0)
            } label: {
                Text(verbatim: percentText)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(VeilTheme.primaryText)
                    .frame(minWidth: 38)
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(Text("inspector.files.image.actual_size.help"))

            Button {
                zoom.stepIn(currentEffective: effectiveScale)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 20, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(VeilTheme.secondaryText)
            .disabled(effectiveScale >= FileImageZoomMode.maxScale - 0.005)
            .help(Text("inspector.files.image.zoom_in"))
            .accessibilityLabel(Text("inspector.files.image.zoom_in"))

            Button {
                zoom = zoom.isFit ? .scale(1.0) : .fit
            } label: {
                Text("inspector.files.image.fit")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(zoom.isFit ? VeilTheme.accent : VeilTheme.secondaryText)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(
                        (zoom.isFit ? VeilTheme.accent : VeilTheme.secondaryText).opacity(0.12),
                        in: Capsule()
                    )
            }
            .buttonStyle(.plain)
            .help(Text("inspector.files.image.fit.help"))
        }
    }
}

/// Tiled 16x16 checkerboard pattern behind transparent pixels; O(1) setup and zero CPU redraw cost.
private struct ImageCheckerboardBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme

    private static let lightTile = makeTile(dark: false)
    private static let darkTile = makeTile(dark: true)

    private static func makeTile(dark: Bool) -> NSImage {
        let size: CGFloat = 16
        let half: CGFloat = 8
        let image = NSImage(size: NSSize(width: size, height: size))
        image.lockFocus()
        let lightColor = NSColor(white: dark ? 0.23 : 0.93, alpha: 1)
        let darkColor = NSColor(white: dark ? 0.17 : 0.85, alpha: 1)
        lightColor.setFill()
        NSRect(x: 0, y: 0, width: size, height: size).fill()
        darkColor.setFill()
        NSRect(x: 0, y: half, width: half, height: half).fill()
        NSRect(x: half, y: 0, width: half, height: half).fill()
        image.unlockFocus()
        return image
    }

    var body: some View {
        Image(nsImage: colorScheme == .dark ? Self.darkTile : Self.lightTile)
            .resizable(resizingMode: .tile)
            .allowsHitTesting(false)
    }
}
