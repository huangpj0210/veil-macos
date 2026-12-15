import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// Pill shown in `BrowserPanel` when the agent has applied a viewport override.
struct BrowserViewportBadge: View {
    let width: UInt32
    let height: UInt32
    let onReset: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "rectangle.dashed")
                .font(.system(size: 10.5))
            Text("browser.viewport.override \(Int64(width)) \(Int64(height))")
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
            Button(action: onReset) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
            }
            .buttonStyle(.plain)
            .help(Text("browser.viewport.reset"))
            .accessibilityLabel(Text("browser.viewport.reset"))
        }
        .foregroundStyle(VeilTheme.secondaryText)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(VeilTheme.surface, in: Capsule())
    }
}

/// Interactive element picker & page annotation overlay for `BrowserPanel`.
/// Converts taps to normalized coordinates, calls `surface.inspect_point`, highlights
/// the matched box, and lets the user send an element note or image crop to chat.
struct BrowserAnnotationOverlay: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let threadID: String
    let page: VPBrowserPage
    let session: SurfaceSession
    @AppStorage(BrowserPreferences.annotationScreenshotKey) private var screenshotModeRaw = BrowserAnnotationScreenshotMode.always.rawValue
    @Binding var active: Bool
    @State private var inspected: VPSurfaceInspectPointResponse?
    @State private var inspectionID: UUID?
    @State private var note = ""

    private var screenshotMode: BrowserAnnotationScreenshotMode {
        BrowserAnnotationScreenshotMode(rawValue: screenshotModeRaw) ?? .always
    }

    var body: some View {
        GeometryReader { proxy in
            let rect = session.displayRect
            ZStack(alignment: .topLeading) {
                // Capture clicks over the live surface when annotation mode is active.
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture { location in
                        inspect(at: location)
                    }

                if let inspected, rect.width > 0, rect.height > 0 {
                    let box = CGRect(
                        x: rect.minX + CGFloat(inspected.boxX) * rect.width,
                        y: rect.minY + CGFloat(inspected.boxY) * rect.height,
                        width: max(8, CGFloat(inspected.boxWidth) * rect.width),
                        height: max(8, CGFloat(inspected.boxHeight) * rect.height)
                    )
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(VeilTheme.accent, lineWidth: 2)
                        .background(VeilTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .frame(width: box.width, height: box.height)
                        .position(x: box.midX, y: box.midY)
                        .allowsHitTesting(false)
                }

                VStack(spacing: 8) {
                    if let inspected {
                        annotationCard(inspected)
                    } else {
                        HStack(spacing: 8) {
                            if inspectionID != nil { ProgressView().controlSize(.small) }
                            Text("browser.annotate.hint")
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.primaryText)
                            Button("browser.annotate.cancel") { active = false }
                                .buttonStyle(SecondaryCapsuleStyle())
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .overlay { Capsule().strokeBorder(VeilTheme.border.opacity(0.5), lineWidth: 1) }
                    }
                    Spacer(minLength: 0)
                }
                .frame(width: proxy.size.width)
                .padding(.top, 10)
            }
        }
        .onChange(of: [page.surfaceID, page.url]) {
            inspectionID = nil
            inspected = nil
        }
    }

    @ViewBuilder private func annotationCard(_ info: VPSurfaceInspectPointResponse) -> some View {
        let title = info.name.isEmpty ? (info.role.isEmpty ? info.tagName : info.role) : "\(info.role): \(info.name)"
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(verbatim: title.isEmpty ? String(localized: "browser.annotate.empty") : title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Button("browser.annotate.cancel") {
                    inspected = nil
                    active = false
                }
                .buttonStyle(SecondaryCapsuleStyle())
            }
            if !info.sourceLocation.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                    Text(verbatim: info.sourceLocation)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .help(Text("browser.annotate.source"))
                    Spacer(minLength: 0)
                    Button {
                        let path = String(info.sourceLocation.prefix { $0 != ":" })
                        window.openTool(.files, for: threadID, filePath: path)
                    } label: {
                        Image(systemName: "arrow.up.forward.square")
                    }
                    .buttonStyle(.plain)
                    .help(Text("browser.annotate.openSource"))
                    .accessibilityLabel(Text("browser.annotate.openSource"))
                }
            }
            if !info.selector.isEmpty {
                Text(verbatim: info.selector)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            TextField("browser.annotate.placeholder", text: $note)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12))
            HStack(spacing: 8) {
                if screenshotMode != .never && !info.cropPng.isEmpty {
                    Button("browser.annotate.attach_image") {
                        attachCrop(info)
                    }
                    .buttonStyle(SecondaryCapsuleStyle())
                }
                Spacer(minLength: 0)
                Button("browser.annotate.add") {
                    addAnnotation(info)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: 360)
        .background(VeilTheme.surfaceRaised, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(VeilTheme.border.opacity(0.6), lineWidth: 1) }
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }

    private func inspect(at point: CGPoint) {
        guard let normalized = session.normalized(point), let client = host.surfaceClient else { return }
        let id = UUID()
        inspectionID = id
        inspected = nil
        Task {
            defer { if inspectionID == id { inspectionID = nil } }
            let req = VPSurfaceInspectPointRequest.with {
                $0.surfaceID = page.surfaceID
                $0.x = Float(normalized.x)
                $0.y = Float(normalized.y)
                $0.includeCrop = (screenshotMode != .never)
            }
            if let response = try? await client.call(.surfaceInspectPoint, req, as: VPSurfaceInspectPointResponse.self),
               inspectionID == id, active {
                inspected = response
            }
        }
    }

    private func addAnnotation(_ info: VPSurfaceInspectPointResponse) {
        let draft = host.draft(for: threadID)
        let summary = [info.role, info.name, info.visibleText].filter { !$0.isEmpty }.joined(separator: " · ")
        draft.browserAnnotations.append(DraftBrowserAnnotation(
            surfaceID: page.surfaceID,
            label: page.label,
            url: page.url,
            selector: info.selector,
            summary: summary,
            note: note,
            sourceLocation: info.sourceLocation
        ))
        if screenshotMode == .always && !info.cropPng.isEmpty {
            uploadCrop(info.cropPng, to: draft)
        }
        note = ""
        inspected = nil
        active = false
        window.revealConversation()
        window.focusComposer()
    }

    private func attachCrop(_ info: VPSurfaceInspectPointResponse) {
        guard !info.cropPng.isEmpty else { return }
        let draft = host.draft(for: threadID)
        uploadCrop(info.cropPng, to: draft)
        inspected = nil
        active = false
        window.revealConversation()
        window.focusComposer()
    }

    private func uploadCrop(_ png: Data, to draft: ThreadDraftModel) {
        let fileName = "browser-\(page.label.isEmpty ? "element" : page.label).png"
        let pending = DraftAttachment(name: fileName, isImage: true)
        draft.attachments.append(pending)
        Task {
            guard let uploaded = await host.uploadBlob(name: fileName, mediaType: "image/png", data: png) else {
                draft.attachments.removeAll { $0.id == pending.id }
                return
            }
            if let index = draft.attachments.firstIndex(where: { $0.id == pending.id }) {
                draft.attachments[index].attachment = uploaded
            }
        }
    }
}
