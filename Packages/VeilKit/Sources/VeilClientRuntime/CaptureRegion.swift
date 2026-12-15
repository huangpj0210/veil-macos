import CoreGraphics
import Foundation

/// SRF-07. Coordinates come from the fitted image itself (origin at top left).
/// Keep integer source pixels so resizing a sheet cannot move a chosen region.
public enum CaptureRegion {
    public static func pixels(from start: CGPoint, to end: CGPoint, display: CGSize, source: CGSize) -> CGRect? {
        guard display.width > 0, display.height > 0, source.width >= 1, source.height >= 1,
              [display.width, display.height, source.width, source.height, start.x, start.y, end.x, end.y].allSatisfy(\.isFinite)
        else { return nil }
        let rect = CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                          width: abs(end.x - start.x), height: abs(end.y - start.y))
            .intersection(CGRect(origin: .zero, size: display))
        guard !rect.isNull, rect.width >= 2, rect.height >= 2 else { return nil }
        let sx = source.width / display.width, sy = source.height / display.height
        // Round inward to avoid including pixels outside a deliberately limited selection.
        let x = ceil(rect.minX * sx), y = ceil(rect.minY * sy)
        let width = floor(rect.maxX * sx) - x, height = floor(rect.maxY * sy) - y
        guard width > 0, height > 0 else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }
}
