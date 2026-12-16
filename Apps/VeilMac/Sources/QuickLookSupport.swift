import AppKit
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

extension View {
    /// Attaches a system Quick Look preview sheet for a local file URL (MAC-06).
    func veilQuickLookPreview(_ url: Binding<URL?>) -> some View {
        quickLookPreview(url)
    }
}

/// Asynchronous extraction of dropped files and raw images from SwiftUI `NSItemProvider`s (MAC-06).
enum ComposerDropHelper {
    static let acceptedTypes: [UTType] = [.fileURL, .image, .png, .jpeg, .tiff]

    @MainActor
    static func handleDrop(
        providers: [NSItemProvider],
        onFiles: @escaping @MainActor ([URL]) -> Void,
        onImageData: @escaping @MainActor (Data) -> Void
    ) -> Bool {
        var handled = false
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                handled = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let url: URL? = if let data = item as? Data {
                        URL(dataRepresentation: data, relativeTo: nil)
                    } else {
                        item as? URL
                    }
                    guard let url, url.isFileURL else { return }
                    Task { @MainActor in onFiles([url]) }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                handled = true
                let loadOriginal: @MainActor @Sendable () -> Void = {
                    provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                        guard let data, !data.isEmpty,
                              let image = NSImage(data: data),
                              let tiff = image.tiffRepresentation,
                              let rep = NSBitmapImageRep(data: tiff),
                              let converted = rep.representation(using: .png, properties: [:]) else {
                            return
                        }
                        Task { @MainActor in onImageData(converted) }
                    }
                }
                provider.loadDataRepresentation(forTypeIdentifier: UTType.png.identifier) { pngData, _ in
                    if let pngData, !pngData.isEmpty {
                        Task { @MainActor in onImageData(pngData) }
                        return
                    }
                    Task { @MainActor in loadOriginal() }
                }
            }
        }
        return handled
    }
}
