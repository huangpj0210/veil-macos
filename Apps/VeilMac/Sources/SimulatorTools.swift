import SwiftUI
import VeilProtocol
import VeilUI

/// DEV-03/05. Local actions always go through the viewer lease at submission.
struct SimulatorTools: View {
    @Environment(\.dismiss) private var dismiss
    let device: VPMobileDevice
    let canSend: Bool
    let submit: (VPMobileAction) -> Void
    @State private var operation = VPMobileOperation.fontSize
    @State private var size = "normal"
    @State private var orientation = "free"
    @State private var network = "wifiOn"
    @State private var coordinates = ""
    @State private var bundle = ""
    @State private var service = "location"
    @State private var permission = "reset"
    @State private var payload = #"{"aps":{"badge":1}}"#

    private var argument: String {
        switch operation {
        case .fontSize: size
        case .rotation: orientation
        case .network: network
        case .setLocation: coordinates.trimmingCharacters(in: .whitespacesAndNewlines)
        case .testPush: payload
        case .appPermission: permission
        default: ""
        }
    }

    private var bundleID: String { bundle.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var bundleRequired: Bool { operation == .appPermission || operation == .testPush }

    private var valid: Bool {
        if bundleRequired && !bundleID.contains(".") { return false }
        if operation == .testPush {
            guard payload.utf8.count <= 4096,
                  let root = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                  root["aps"] is [String: Any], root["Simulator Target Bundle"] == nil else { return false }
        }
        return operation == .clearLocation || !argument.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: HiddenControlVisuals.visualize(device.name)).font(.headline)
            Form {
                Picker("mobile.operation", selection: $operation) {
                    Text("sim.size").tag(VPMobileOperation.fontSize)
                    if device.kind == .simulator {
                        Text("sim.location").tag(VPMobileOperation.setLocation)
                        Text("sim.clear").tag(VPMobileOperation.clearLocation)
                        if device.owned {
                            Text("sim.push").tag(VPMobileOperation.testPush)
                            Text("sim.privacy").tag(VPMobileOperation.appPermission)
                        }
                    } else if device.kind == .emulator {
                        Text("sim.rotation").tag(VPMobileOperation.rotation)
                        Text("sim.network").tag(VPMobileOperation.network)
                    }
                }
                if bundleRequired {
                    TextField("mobile.bundle", text: $bundle)
                }
                fields
            }
            HStack {
                Spacer()
                Button("capture.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("sim.apply") {
                    guard canSend, valid else { return }
                    submit(.with {
                        $0.operation = operation
                        $0.argument = argument
                        if bundleRequired { $0.bundleID = bundleID }
                        if operation == .appPermission { $0.permissionService = service }
                    })
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSend || !valid)
            }
        }.frame(width: 415).padding(20)
    }

    @ViewBuilder private var fields: some View {
        switch operation {
        case .fontSize:
            Picker("sim.size", selection: $size) {
                Text("sim.small").tag("small")
                Text("sim.normal").tag("normal")
                Text("sim.large").tag("large")
                Text("sim.accessibility").tag("accessibility")
            }
        case .rotation:
            Picker("sim.rotation", selection: $orientation) {
                Text("sim.auto").tag("free")
                ForEach(0..<4) { n in
                    Text(verbatim: Measurement(value: Double(n * 90), unit: UnitAngle.degrees)
                        .formatted(.measurement(width: .narrow))).tag(String(n))
                }
            }
        case .network:
            Picker("sim.network", selection: $network) {
                Text("sim.wifiOn").tag("wifiOn")
                Text("sim.wifiOff").tag("wifiOff")
                Text("sim.dataOn").tag("dataOn")
                Text("sim.dataOff").tag("dataOff")
            }
        case .setLocation:
            TextField("sim.coords", text: $coordinates)
            Text("sim.example").font(.callout).foregroundStyle(.secondary)
        case .testPush:
            TextEditor(text: $payload).font(.body.monospaced()).frame(height: 115)
                .accessibilityLabel(Text("sim.push"))
            Text("sim.payload").font(.callout).foregroundStyle(.secondary)
        case .appPermission:
            Picker("sim.privacy", selection: $service) {
                Text("sim.locationService").tag("location")
                Text("sim.photos").tag("photos")
                Text("sim.photosAdd").tag("photos-add")
                Text("sim.calendar").tag("calendar")
                Text("sim.contacts").tag("contacts")
                Text("sim.reminders").tag("reminders")
            }
            Picker("sim.decision", selection: $permission) {
                Text("sim.reset").tag("reset")
                Text("sim.allow").tag("grant")
                Text("sim.deny").tag("revoke")
            }
            Text("sim.warning").font(.callout).foregroundStyle(.secondary)
        default:
            EmptyView()
        }
    }
}
