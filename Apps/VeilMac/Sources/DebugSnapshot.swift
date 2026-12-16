#if DEBUG
import AppKit
import Darwin

/// Development only: `-VeilSnapshot /path/prefix` makes the app write a PNG of
/// its main window every two seconds (`prefix-latest.png`), so layouts can be
/// checked without screen-recording access; `-VeilAppearance dark|light`
/// forces an appearance for them, and `-VeilSnapshotSize WxH` resizes restored
/// main windows once before the first snapshot. Release builds do not contain it.
@MainActor
enum DebugSnapshot {
    private static var started = false

    static func startIfRequested() {
        switch UserDefaults.standard.string(forKey: "VeilAppearance") {
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        default: break
        }
        guard !started, let prefix = UserDefaults.standard.string(forKey: "VeilSnapshot") else { return }
        started = true
        let initialSize = UserDefaults.standard.string(forKey: "VeilSnapshotSize").flatMap { parseSize($0) }
        Task { @MainActor in
            var pendingSize = initialSize
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                // The largest window is `prefix-latest.png`; sheets and others follow as `-2`, `-3`…
                var windows = visibleWindows()
                if let size = pendingSize {
                    let mainWindows = windows.filter { isMainWindow($0) }
                    if !mainWindows.isEmpty {
                        for window in mainWindows {
                            applySize(size, to: window)
                        }
                        pendingSize = nil
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled else { break }
                        windows = visibleWindows()
                    }
                }
                for (index, window) in windows.enumerated() {
                    guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    let name = index == 0 ? "\(prefix)-latest.png" : "\(prefix)-latest-\(index + 1).png"
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: name))
                    // As the window server shows it: materials, glass and the window's shadow.
                    if let image = composited(window) {
                        let shown = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                        try? shown?.write(to: URL(fileURLWithPath: "\(prefix)-window-\(index + 1).png"))
                    }
                }
            }
        }
    }

    private static func visibleWindows() -> [NSWindow] {
        NSApp.windows
            .filter { $0.isVisible && $0.contentView != nil }
            .sorted { $0.frame.width > $1.frame.width }
    }

    private static func parseSize(_ value: String) -> NSSize? {
        let parts = value.lowercased().split(separator: "x", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let width = Double(parts[0].trimmingCharacters(in: .whitespaces)),
              let height = Double(parts[1].trimmingCharacters(in: .whitespaces)),
              width.isFinite, height.isFinite, width > 0, height > 0 else {
            return nil
        }
        return NSSize(width: width, height: height)
    }

    private static func isMainWindow(_ window: NSWindow) -> Bool {
        !(window is NSPanel)
            && window.level == .normal
            && window.sheetParent == nil
            && window.parent == nil
            && window.canBecomeMain
    }

    private static func applySize(_ size: NSSize, to window: NSWindow) {
        let screen = window.screen ?? NSScreen.main ?? NSScreen.screens.first
        var targetSize = size
        if let visible = screen?.visibleFrame {
            targetSize.width = min(targetSize.width, visible.width)
            targetSize.height = min(targetSize.height, visible.height)
        }
        var origin = NSPoint(
            x: window.frame.minX,
            y: window.frame.maxY - targetSize.height
        )
        if let visible = screen?.visibleFrame {
            origin.x = max(visible.minX, min(origin.x, visible.maxX - targetSize.width))
            origin.y = min(visible.maxY - targetSize.height, max(origin.y, visible.minY))
        }
        window.setFrame(NSRect(origin: origin, size: targetSize), display: true)
        window.layoutIfNeeded()
        window.displayIfNeeded()
    }

    private typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    /// `CGWindowListCreateImage` is gone from the SDK but not from the system;
    /// an app may capture its own windows with it.
    private static let createImage: CreateImage? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY),
              let symbol = dlsym(handle, "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(symbol, to: CreateImage.self)
    }()

    private static func composited(_ window: NSWindow) -> CGImage? {
        // Only this window (kCGWindowListOptionIncludingWindow), framing and shadow included.
        guard window.windowNumber > 0, let number = UInt32(exactly: window.windowNumber) else { return nil }
        return createImage?(.null, 1 << 3, number, 0)?.takeRetainedValue()
    }
}
#endif
