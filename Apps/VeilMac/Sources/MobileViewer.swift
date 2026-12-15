import AppKit
import SwiftUI
import VeilProtocol
import UniformTypeIdentifiers

/// Local viewer for the public SDK capture fallback. A hidden tab never
/// schedules a capture. There is no frame queue: only one request in flight.
struct MobileViewer: View {
    @Environment(HostStore.self) private var host
    let threadID: String
    let device: VPMobileDevice
    let viewer: String
    let isActive: Bool
    @State private var frame: VPMobileFrame?
    @State private var image: NSImage?
    @State private var failed = false
    @State private var retry = 0
    @State private var pending = false
    @State private var confirmingGrant = false
    @State private var showSettings = false
    @State private var entry = ""
    @State private var operation: VPMobileOperation = .openURL
    @State private var proposed: URL?
    @State private var ports = [UInt32]()
    @State private var mapped = Set<UInt32>()
    @State private var exporting = false
    @State private var captured = Data()
    @State private var annotation: SurfaceCapture?
    @State private var began: Date?

    private var android: Bool { device.kind == .android || device.kind == .emulator }
    private var simulated: Bool { device.kind == .simulator || device.kind == .emulator }
    private var physical: Bool { device.kind == .android || device.kind == .ios }
    private var controls: Bool { isActive && frame?.controller == true && frame?.agentThreadID.isEmpty == true && !pending && !failed }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("mobile.lowRate").foregroundStyle(.secondary)
                Spacer()
                if image != nil {
                    if frame?.agentThreadID.isEmpty == false { Text("mobile.agent") }
                    else if !android { Text("mobile.noTouch") }
                    else if frame?.controller == true { Text("mobile.control") }
                    else { Text("mobile.watch") }
                    Button {
                        if let frame { annotation = SurfaceCapture(threadID: threadID, png: frame.png) }
                    } label: { Label("capture.title", systemImage: "crop") }
                    .labelStyle(.iconOnly)
                    .help(Text("capture.title"))
                    .accessibilityLabel(Text("capture.title"))
                    Button {
                        if let frame { captured = frame.png; exporting = true }
                    } label: { Label("mobile.save", systemImage: "camera") }
                    .labelStyle(.iconOnly)
                    .help(Text("mobile.save"))
                    .accessibilityLabel(Text("mobile.save"))
                }
            }.font(.caption)
            if (device.owned && simulated) || physical {
                if frame?.agentThreadID.isEmpty == false || failed {
                    Button("mobile.takeover") { control(.takeover) }.disabled(pending)
                } else if controls {
                    Button("mobile.grant") { confirmingGrant = true }
                }
            }
            if failed {
                ContentUnavailableView {
                    Label("mobile.previewFailed", systemImage: "iphone.slash")
                } description: {
                    Text("mobile.check")
                } actions: {
                    Button("mobile.refresh") { retry += 1 }
                }
            } else if let image, let frame {
                GeometryReader { proxy in
                    let scale = min(proxy.size.width / CGFloat(frame.width), proxy.size.height / CGFloat(frame.height))
                    let width = CGFloat(frame.width) * scale
                    let height = CGFloat(frame.height) * scale
                    Image(nsImage: image).resizable().frame(width: width, height: height)
                        .accessibilityLabel(Text(verbatim: device.name))
                        .contentShape(Rectangle())
                        .gesture(gesture(scale: scale), including: android && controls ? .all : .none)
                        .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                }
                if frame.controller && frame.agentThreadID.isEmpty {
                    actions.disabled(!controls)
                }
            } else {
                Spacer()
                ProgressView("mobile.connecting")
                Spacer()
            }
        }
        .padding(10)
        .task(id: "\(isActive)-\(retry)") {
            guard isActive else { return }
            failed = false
            if device.kind == .emulator { await refreshPorts() }
            while !Task.isCancelled {
                let next: VPMobileFrame? = try? await host.request(.mobilePreview, VPMobileWatch.with {
                    $0.id = device.id; $0.viewer = viewer
                })
                guard !Task.isCancelled else { break }
                guard let next, next.width > 0, next.height > 0, let bitmap = NSImage(data: next.png) else {
                    image = nil; frame = nil; failed = true
                    break
                }
                image = bitmap
                frame = next
                do { try await Task.sleep(for: .milliseconds(450)) } catch { break }
            }
        }
        .onDisappear { release() }
        .confirmationDialog("mobile.grant", isPresented: $confirmingGrant) {
            Button("mobile.grant") {
                control(.grant, argument: physical ? "physical_confirmed" : "")
            }
        } message: {
            Text(physical ? "mobile.physical.grant_warning" : "mobile.consent")
        }
        .onChange(of: isActive) { _, active in if !active { release() } }
        .dropDestination(for: URL.self) { urls, _ in
            guard controls, (simulated || physical), urls.count == 1, let file = urls.first, file.isFileURL else { return false }
            proposed = file
            return true
        }
        .confirmationDialog("mobile.import", isPresented: Binding(get: { proposed != nil }, set: { if !$0 { proposed = nil } }),
                            presenting: proposed) { url in
            let ext = url.pathExtension.lowercased()
            if ["app", "ipa", "apk"].contains(ext) {
                Button("mobile.install") { send(.install, argument: url.path) }
            } else if device.kind == .simulator || device.kind == .emulator || device.kind == .android {
                Button("mobile.media") { send(.media, argument: url.path) }
            }
        } message: { url in Text(verbatim: url.path) }
        .sheet(isPresented: $showSettings) {
            SimulatorTools(device: device, canSend: controls) { input in
                send(input.operation, argument: input.argument, touch: input)
            }
        }
        .sheet(item: $annotation) { SurfaceCaptureSheet(capture: $0) }
        .fileExporter(isPresented: $exporting, document: MobileScreenshot(png: captured),
                      contentType: .png, defaultFilename: device.name) { outcome in
            captured = Data()
            if case .failure = outcome { host.presentedError = VPVeilError(code: VPErrorCode.mobileActionFailed) }
        }
    }

    private var actions: some View {
        VStack(spacing: 8) {
            if android {
                HStack {
                    Button("mobile.back") { send(.back) }
                    Button("mobile.home") { send(.home) }
                    Button("mobile.recents") { send(.recents) }
                    Menu("mobile.hardware_keys") {
                        Button("mobile.key.power") { send(.hardwareKey, argument: "power") }
                        Button("mobile.key.volume_up") { send(.hardwareKey, argument: "volumeUp") }
                        Button("mobile.key.volume_down") { send(.hardwareKey, argument: "volumeDown") }
                        Button("mobile.key.enter") { send(.hardwareKey, argument: "enter") }
                    }.fixedSize()
                }
            }
            HStack {
                Picker("mobile.operation", selection: $operation) {
                    if device.kind != .ios {
                        Text("mobile.url").tag(VPMobileOperation.openURL)
                    }
                    Text("mobile.launch").tag(VPMobileOperation.launch)
                    if device.kind != .ios {
                        Text("mobile.terminate").tag(VPMobileOperation.terminate)
                    }
                    if android { Text("mobile.text").tag(VPMobileOperation.text) }
                    if device.kind == .simulator { Text("mobile.paste_clipboard").tag(VPMobileOperation.pasteText) }
                }.labelsHidden().fixedSize()
                .onAppear {
                    if device.kind == .ios && operation == .openURL { operation = .launch }
                }
                TextField(placeholder, text: $entry)
                    .onSubmit { if !entry.isEmpty { send(operation, argument: entry) } }
                    .onChange(of: operation) { _, _ in entry = "" }
                Button("mobile.send") { send(operation, argument: entry) }.disabled(entry.isEmpty)
            }
            HStack {
                Button("mobile.file") { chooseFile() }
                Spacer()
                if simulated {
                    Menu("mobile.tools") {
                        Button("mobile.light") { send(.appearanceLight) }
                        Button("mobile.dark") { send(.appearanceDark) }
                        if (host.surfaceClient != nil) {
                            Button("sim.tools") { showSettings = true }
                        }
                        if device.kind == .emulator {
                            Divider()
                            Button("mobile.findPorts") { Task { await refreshPorts() } }
                            ForEach(ports.filter { !mapped.contains($0) }, id: \.self) { port in
                                Button("mobile.map \(String(port))") { send(.reverse, port: port) }
                            }
                            ForEach(mapped.sorted(), id: \.self) { port in
                                Button("mobile.unmap \(String(port))") { send(.reverseRemove, port: port) }
                            }
                        }
                    }.fixedSize()
                }
            }
        }.controlSize(.small)
    }

    private var placeholder: LocalizedStringKey {
        switch operation {
        case .text: "mobile.ascii"
        case .pasteText: "mobile.paste_clipboard.placeholder"
        case .launch, .terminate: "mobile.bundle"
        default: "mobile.http"
        }
    }

    private func gesture(scale: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0).onChanged { value in
            if began == nil { began = value.time }
        }.onEnded { value in
            defer { began = nil }
            guard let frame, controls, scale > 0 else { return }
            func pixel(_ coordinate: CGFloat, _ limit: UInt32) -> UInt32 {
                UInt32(max(0, min(CGFloat(limit - 1), coordinate / scale)))
            }
            let touch = VPMobileAction.with {
                $0.x = pixel(value.startLocation.x, frame.width)
                $0.y = pixel(value.startLocation.y, frame.height)
                $0.endX = pixel(value.location.x, frame.width)
                $0.endY = pixel(value.location.y, frame.height)
                $0.durationMs = UInt32(max(50, min(3000, value.time.timeIntervalSince(began ?? value.time) * 1000)))
            }
            let isTap = hypot(value.translation.width, value.translation.height) < 3 && touch.durationMs < 450
            send(isTap ? .tap : .swipe, touch: touch)
        }
    }

    private func refreshPorts() async {
        let result: VPLocalServiceList? = try? await host.request(.localServices, VPLocalServiceListRequest.with { $0.threadID = threadID })
        ports = Set(result?.services.map(\.port) ?? []).sorted()
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = device.kind == .simulator || device.kind == .ios
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if device.kind == .simulator {
            panel.allowedContentTypes = [.applicationBundle, .jpeg, .png, .heic, .mpeg4Movie, .quickTimeMovie]
        } else if device.kind == .ios {
            panel.allowedContentTypes = [.applicationBundle, UTType(filenameExtension: "ipa") ?? .data]
        } else {
            panel.allowedContentTypes = [UTType(filenameExtension: "apk") ?? .data, .jpeg, .png, .heic, .mpeg4Movie, .quickTimeMovie]
        }
        if panel.runModal() == .OK { proposed = panel.url }
    }

    private func send(_ op: VPMobileOperation, argument: String = "", port: UInt32 = 0, touch: VPMobileAction = .init()) {
        guard controls, let frame else { return }
        var input = touch
        input.id = device.id
        input.viewer = viewer
        input.threadID = threadID
        input.frameID = frame.frameID
        input.operation = op
        input.argument = argument
        input.port = port
        pending = true
        Task {
            defer { pending = false }
            let result: VPEmpty? = await host.call(.mobileAction, input)
            if result != nil {
                if op == .text { entry = "" }
                if op == .reverse { mapped.insert(port) }
                if op == .reverseRemove { mapped.remove(port) }
            }
        }
    }

    private func control(_ operation: VPMobileOperation, argument: String = "") {
        guard !pending, operation == .takeover || controls else { return }
        let input = VPMobileAction.with {
            $0.id = device.id
            $0.operation = operation
            $0.viewer = viewer
            $0.frameID = frame?.frameID ?? ""
            $0.threadID = threadID
            $0.argument = argument
        }
        pending = true
        Task {
            let _: VPEmpty? = await host.call(.mobileAction, input)
            pending = false
            frame = nil
            image = nil
            retry += 1
        }
    }

    private func release() {
        frame = nil; image = nil; entry = ""; began = nil
        let action = VPMobileAction.with { $0.id = device.id; $0.viewer = viewer; $0.operation = .release }
        Task { let _: VPEmpty? = try? await host.request(.mobileAction, action) }
    }
}

private struct MobileScreenshot: FileDocument {
    static var readableContentTypes: [UTType] { [.png] }
    var png: Data
    init(png: Data) { self.png = png }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        png = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: png) }
}
