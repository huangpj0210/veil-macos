import Foundation
import QuartzCore

/// Hosting Chromium's native GPU Core Animation context (architecture §10.4).
///
/// The browser kernel runs CEF in native windowed Alloy mode and observes
/// Chromium's `DisplayCALayerTree` `CALayerHost` inside `RenderWidgetHostViewCocoa`.
/// The viewer embeds that GPU `CAContext` ID directly with `CALayerHost`, so
/// WindowServer composites Chromium's GPU frames straight into this window:
/// the exact model of Chromium's browser/GPU processes and ChatGPT Atlas. Nothing
/// is copied or decoded here, and resizes show as soon as Chromium commits.
///
/// `CALayerHost` is a private QuartzCore class. Its absence is checked at run
/// time; the viewer then falls back to on-demand screencast video.
enum RemoteLayer {
    /// Whether this viewer asks for the layer. `-VeilBrowserLayer NO` (or the
    /// same user default) keeps the H.264 path; Debug snapshots need decoded
    /// frames, so they keep it too.
    static var preferred: Bool {
        #if os(macOS)
        guard isAvailable, !DebugFrameMirror.enabled else { return false }
        return UserDefaults.standard.object(forKey: "VeilBrowserLayer") as? Bool ?? true
        #else
        false
        #endif
    }

    static var isAvailable: Bool {
        #if os(macOS)
        guard let host = hostClass else { return false }
        return host.instancesRespond(to: setContextSelector)
        #else
        false
        #endif
    }

    /// A layer showing the context `id`, origin at its top-left.
    static func host(_ id: UInt32) -> CALayer? {
        #if os(macOS)
        guard let host = hostClass as? CALayer.Type, isAvailable else { return nil }
        let layer = host.init()
        layer.anchorPoint = .zero
        layer.position = .zero
        layer.actions = ["transform": NSNull(), "position": NSNull(), "bounds": NSNull()]
        setContext(id, on: layer)
        return layer
        #else
        nil
        #endif
    }

    static func setContext(_ id: UInt32, on layer: CALayer) {
        #if os(macOS)
        guard layer.responds(to: setContextSelector), let method = layer.method(for: setContextSelector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, UInt32) -> Void
        unsafeBitCast(method, to: Setter.self)(layer, setContextSelector, id)
        #endif
    }

    #if os(macOS)
    private static let hostClass: AnyClass? = NSClassFromString("CALayerHost")
    private static let setContextSelector = NSSelectorFromString("setContextId:")
    #endif
}
