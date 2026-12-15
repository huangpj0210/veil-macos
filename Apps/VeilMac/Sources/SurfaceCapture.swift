import AppKit
import SwiftUI
import VeilClientRuntime
import VeilUI

/// An explicit, local snapshot for a person's draft. Never read the display
/// or the compositor: the frame is supplied by the host over VP.
struct SurfaceCapture: Identifiable {
    let id = UUID()
    let threadID: String
    let png: Data
}

struct SurfaceCaptureSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    @Environment(\.dismiss) private var dismiss
    let capture: SurfaceCapture
    private let bitmap: CGImage?
    @State private var region: CGRect?
    @State private var attempted = false
    @State private var note = ""
    @State private var busy = false
    @State private var failed = false

    init(capture: SurfaceCapture) {
        self.capture = capture
        bitmap = NSBitmapImageRep(data: capture.png)?.cgImage
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("capture.title").font(.headline)
                Spacer()
                if attempted {
                    Button("capture.full") { region = nil; attempted = false }
                }
            }
            Text("capture.guide").font(.callout).foregroundStyle(.secondary)
            if let bitmap {
                GeometryReader { proxy in
                    let source = CGSize(width: bitmap.width, height: bitmap.height)
                    let scale = min(proxy.size.width / source.width, proxy.size.height / source.height)
                    let display = CGSize(width: source.width * scale, height: source.height * scale)
                    Image(decorative: bitmap, scale: 1)
                        .resizable()
                        .frame(width: display.width, height: display.height)
                        .overlay {
                            if let region {
                                let box = CGRect(x: region.minX * scale, y: region.minY * scale,
                                                 width: region.width * scale, height: region.height * scale)
                                ZStack {
                                    Path { path in
                                        path.addRect(CGRect(origin: .zero, size: display))
                                        path.addRect(box)
                                    }.fill(.black.opacity(0.46), style: FillStyle(eoFill: true))
                                    Path(box).stroke(.white, lineWidth: 1.5)
                                }
                            }
                        }
                        .contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                            attempted = true
                            region = CaptureRegion.pixels(from: drag.startLocation, to: drag.location,
                                                          display: display, source: source)
                        })
                        .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            }
            if bitmap == nil || failed { Text("capture.failed").foregroundStyle(.orange) }
            if attempted && region == nil { Text("capture.invalid").foregroundStyle(.orange) }
            TextField("capture.note", text: $note, axis: .vertical).lineLimit(1...4).textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("capture.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(region == nil ? LocalizedStringKey("capture.attachFull") : LocalizedStringKey("capture.attachRegion")) {
                    if let bitmap { attach(bitmap) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(bitmap == nil || (attempted && region == nil))
            }
        }
        .padding(20)
        .frame(width: 620, height: 530)
        .disabled(busy)
        .interactiveDismissDisabled(busy)
    }

    private func attach(_ image: CGImage) {
        let pixels: CGImage
        if let region {
            guard let crop = image.cropping(to: region) else { failed = true; return }
            pixels = crop
        } else {
            guard !attempted else { return }
            pixels = image
        }
        // Encode a fresh bitmap. Never fall back to the full PNG if cropping fails.
        guard let data = NSBitmapImageRep(cgImage: pixels).representation(using: .png, properties: [:]) else {
            failed = true
            return
        }
        busy = true
        let thread = capture.threadID
        let fileName = "capture-\(capture.id.uuidString.prefix(8)).png"
        let comment = note.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            defer { busy = false }
            guard let attachment = await host.uploadBlob(name: fileName, mediaType: "image/png", data: data) else {
                failed = true
                return
            }
            let draft = host.draft(for: thread)
            draft.attachments.append(DraftAttachment(name: fileName, isImage: true, attachment: attachment))
            if !comment.isEmpty { draft.text += (draft.text.isEmpty ? "" : "\n") + comment }
            dismiss()
            if window.selectedThread != thread { window.go(.thread(thread)) }
            window.revealConversation()
            window.nsWindow?.makeKeyAndOrderFront(nil)
            window.focusComposer()
        }
    }
}
