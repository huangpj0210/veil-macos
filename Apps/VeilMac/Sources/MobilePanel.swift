import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

struct MobilePanel: View {
    @Environment(HostStore.self) private var host
    @Environment(WindowModel.self) private var window
    let threadID: String
    let isActive: Bool
    @State private var inventory: VPMobileInventory?
    @State private var selection: VPMobileDevice?
    @State private var viewer = UUID().uuidString
    @State private var refresh = 0
    @State private var loading = false
    @State private var pending = false
    @State private var failure = false
    @State private var confirming: VPMobileDevice?

    var body: some View {
        VStack(spacing: 0) {
            if let selection {
                HStack {
                    Button { self.selection = nil; refresh += 1 } label: {
                        Label("mobile.all", systemImage: "chevron.left")
                    }
                    .buttonStyle(.link)
                    Spacer()
                    Text(verbatim: HiddenControlVisuals.visualize(selection.name)).fontWeight(.medium).lineLimit(1)
                    if !window.surfaceWindows.contains(.device(threadID, selection.id)) {
                        ChromeButton("rectangle.portrait.and.arrow.right", help: "surface.window.detach") {
                            window.surfaceWindows.device(selection, threadID: threadID, host: host, owner: window)
                        }
                        .accessibilityIdentifier("device.detach")
                    }
                }.padding(10)
                Divider()
                let target = SurfaceWindows.Target.device(threadID, selection.id)
                if window.surfaceWindows.contains(target) {
                    DetachedSurface(target: target)
                } else {
                    MobileViewer(threadID: threadID, device: selection, viewer: viewer, isActive: isActive)
                        .id(selection.id)
                }
            } else {
                HStack {
                    Text("inspector.tab.devices").font(.headline)
                    Spacer()
                    if loading || pending { ProgressView().controlSize(.small) }
                    Button { refresh += 1 } label: { Label("mobile.refresh", systemImage: "arrow.clockwise") }
                        .disabled(loading || pending)
                }.padding(10)
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if failure { Text("mobile.listFailed").foregroundStyle(.orange) }
                        if let inventory {
                            let running = inventory.devices.filter { $0.state == "ready" }
                            if !running.isEmpty {
                                let ownedCount = running.filter(\.owned).count
                                let totalMem = running.reduce(UInt64(0)) { $0 + $1.memoryBytes }
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Image(systemName: "memorychip")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Text("mobile.resources.summary \(running.count) \(ownedCount)")
                                            .font(.caption.weight(.medium))
                                        if totalMem > 0 {
                                            Spacer()
                                            Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(clamping: totalMem), countStyle: .memory))
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    if ownedCount > 0 {
                                        Text("mobile.resources.auto_stop")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .padding(8)
                                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                            }
                            if inventory.devices.isEmpty { Text("mobile.empty") }
                            ForEach([VPMobileKind.simulator, .ios, .emulator, .avd, .android], id: \.rawValue) { kind in
                                let rows = inventory.devices.filter { $0.kind == kind }
                                if !rows.isEmpty {
                                    Text(kindTitle(kind)).font(.headline).padding(.top, 6)
                                    ForEach(rows, id: \.id) { device in row(device) }
                                }
                            }
                            ForEach(inventory.issues, id: \.self) { issue in
                                Label(hint(issue), systemImage: "info.circle")
                                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }
            }
        }
        .task(id: "\(isActive)-\(refresh)-\(selection?.id ?? "")") {
            guard isActive, selection == nil else { return }
            loading = true
            let result: VPMobileInventory? = try? await host.request(.mobileList, VPEmpty())
            guard !Task.isCancelled else { return }
            loading = false
            failure = result == nil
            inventory = result
        }
        .confirmationDialog("mobile.physical", isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            presenting: confirming) { device in
            Button("mobile.connect") { selection = device }
        } message: { _ in Text("mobile.privacy") }
    }

    private func row(_ device: VPMobileDevice) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: HiddenControlVisuals.visualize(device.name)).lineLimit(2)
                    HStack(spacing: 5) {
                        if !device.version.isEmpty { Text(verbatim: device.version) }
                        Text(hint(device.state))
                        if device.owned { Text("mobile.owned") }
                        if device.memoryBytes > 0 {
                            Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(clamping: device.memoryBytes), countStyle: .memory))
                        }
                    }.foregroundStyle(.secondary).font(.caption)
                }
                Spacer()
                if device.state == "ready" {
                    Button("mobile.connect") {
                        if device.kind == .android || device.kind == .ios { confirming = device }
                        else { selection = device }
                    }
                } else if device.state == "stopped" {
                    Button("mobile.start") { perform(.boot, device: device) }
                }
                if device.owned {
                    Button("mobile.stop", role: .destructive) { perform(.shutdown, device: device) }
                }
            }
            .buttonStyle(.bordered).controlSize(.small).disabled(pending || loading)
            ForEach(device.issues, id: \.self) { issue in
                Text(hint(issue)).font(.caption).foregroundStyle(.secondary)
            }
            Divider()
        }
    }

    private func perform(_ operation: VPMobileOperation, device: VPMobileDevice) {
        pending = true
        Task {
            let result: VPEmpty? = await host.call(.mobileAction, VPMobileAction.with {
                $0.id = device.id; $0.viewer = viewer; $0.operation = operation
            })
            if result != nil && operation == .boot { try? await Task.sleep(for: .seconds(1)) }
            pending = false
            refresh += 1
        }
    }

    private func kindTitle(_ kind: VPMobileKind) -> LocalizedStringKey {
        switch kind {
        case .ios: "mobile.ios"
        case .simulator: "mobile.simulator"
        case .avd: "mobile.avd"
        case .emulator: "mobile.emulator"
        default: "mobile.android"
        }
    }

    private func hint(_ key: String) -> LocalizedStringKey {
        switch key {
        case "adb": "mobile.hint.adb"
        case "avd": "mobile.hint.avd"
        case "emulator": "mobile.hint.emulator"
        case "xcode": "mobile.hint.xcode"
        case "runtime": "mobile.hint.runtime"
        case "devicectl": "mobile.hint.devicectl"
        case "developer": "mobile.hint.developer"
        case "diskImage": "mobile.hint.diskImage"
        case "locked": "mobile.hint.locked"
        case "pairing": "mobile.hint.pairing"
        case "offline": "mobile.hint.offline"
        case "unauthorized": "mobile.hint.unauthorized"
        case "ready": "mobile.ready"
        case "starting": "mobile.starting"
        case "stopped": "mobile.stopped"
        default: "mobile.unavailable"
        }
    }
}
