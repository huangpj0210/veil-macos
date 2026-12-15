import Foundation
import ImageIO
import VeilEngine
import VeilProtocol

enum MobileFrames {
    /// Keep VP messages well inside the frame limit. Coordinates always use
    /// the original panel size even if a high-resolution capture is reduced.
    static func decode(_ data: Data) throws -> VPMobileFrame {
        let failed = DomainError(VPErrorCode.mobileActionFailed)
        guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
              let image = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatusAtIndex(image, 0) == .statusComplete,
              let metadata = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let width = metadata[kCGImagePropertyPixelWidth] as? UInt32,
              let height = metadata[kCGImagePropertyPixelHeight] as? UInt32,
              width > 0, height > 0, width <= 8192, height <= 8192, width * height <= 24_000_000 else { throw failed }
        var result = VPMobileFrame()
        result.width = width
        result.height = height
        if data.count <= 6 << 20 {
            result.png = data
        } else {
            let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                           kCGImageSourceThumbnailMaxPixelSize: 1200] as [CFString: Any]
            let output = NSMutableData()
            guard let preview = CGImageSourceCreateThumbnailAtIndex(image, 0, options as CFDictionary),
                  let destination = CGImageDestinationCreateWithData(output, "public.png" as CFString, 1, nil) else { throw failed }
            CGImageDestinationAddImage(destination, preview, nil)
            guard CGImageDestinationFinalize(destination), output.length <= 6 << 20 else { throw failed }
            result.png = output as Data
        }
        return result
    }
}

/// Bind gestures to the current controller and display geometry. A second
/// viewer may watch, but must acquire its own lease after release/expiry.
struct MobileLease {
    let viewer: String
    let frame: String
    let width: UInt32
    let height: UInt32
    let expires: ContinuousClock.Instant

    static func claim(_ existing: Self?, viewer: String, image: inout VPMobileFrame,
                      now: ContinuousClock.Instant = .now) -> Self {
        if let existing, existing.expires > now, existing.viewer != viewer {
            image.controller = false
            image.frameID = ""
            return existing
        }
        let same = existing.map { $0.viewer == viewer && $0.expires > now && $0.width == image.width && $0.height == image.height }
        image.controller = true
        image.frameID = (same == true ? existing?.frame : nil) ?? UUID().uuidString
        return Self(viewer: viewer, frame: image.frameID, width: image.width, height: image.height, expires: now + .seconds(12))
    }

    func authorizes(_ action: VPMobileAction, now: ContinuousClock.Instant = .now) -> Bool {
        action.viewer == viewer && action.frameID == frame && now < expires
    }
}
