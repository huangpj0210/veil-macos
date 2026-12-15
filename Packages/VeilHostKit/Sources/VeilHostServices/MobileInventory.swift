import Foundation
import VeilProtocol

/// Only the host retains hardware identifiers and SDK transport addresses.
/// Identity includes the ADB transport so a recycled serial does not inherit a viewer.
struct MobileTarget: Sendable {
    var info: VPMobileDevice
    let address: String
    let transport: String?
    var avd: String?
    var key: String { "\(info.kind.rawValue)/\(address)/\(transport ?? "")" }
    var adbSelector: [String] { transport.map { ["-t", $0] } ?? ["-s", address] }

    init(kind: VPMobileKind, name: String, address: String, state: String,
         version: String = "", issues: [String] = [], transport: String? = nil) {
        self.address = address
        self.transport = transport
        self.info = .with {
            $0.id = UUID().uuidString
            $0.kind = kind
            $0.name = String(name.prefix(140))
            $0.state = state
            $0.version = String(version.prefix(32))
            $0.issues = issues
        }
    }
}

enum MobileInventory {
    typealias Object = [String: Any]

    static func simulators(_ data: Data) -> [MobileTarget]? {
        let prefix = "com.apple.CoreSimulator.SimRuntime.iOS-"
        guard let root = try? JSONSerialization.jsonObject(with: data) as? Object,
              let groups = root["devices"] as? [String: [Object]] else { return nil }
        var rows = [MobileTarget]()
        for (runtime, devices) in groups where runtime.hasPrefix(prefix) {
            let version = runtime.dropFirst(prefix.count).replacingOccurrences(of: "-", with: ".")
            for item in devices {
                guard item["isAvailable"] as? Bool != false, let name = item["name"] as? String,
                      let id = item["udid"] as? String, UUID(uuidString: id) != nil else { continue }
                let state: String = switch item["state"] as? String {
                case "Booted": "ready"
                case "Shutdown": "stopped"
                default: "starting"
                }
                rows.append(.init(kind: .simulator, name: name, address: id, state: state, version: version))
            }
        }
        return rows
    }

    static func phones(_ data: Data) -> [MobileTarget]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? Object,
              let result = root["result"] as? Object, let devices = result["devices"] as? [Object] else { return nil }
        return devices.compactMap { device in
            let props = device["properties"] as? Object
            let hardware = (props?["hardware"] ?? device["hardwareProperties"]) as? Object
            let conn = (props?["connection"] ?? device["connectionProperties"]) as? Object
            let state = props?["state"] as? Object
            let os = props?["software"] as? Object
            let legacy = device["deviceProperties"] as? Object
            guard hardware?["reality"] as? String == "physical",
                  ["iOS", "iPadOS"].contains(hardware?["platform"] as? String ?? ""),
                  let id = device["identifier"] as? String, UUID(uuidString: id) != nil,
                  let name = (state?["name"] ?? legacy?["name"] ?? hardware?["marketingName"]) as? String else { return nil }
            let version = (os?["osVersionNumber"] ?? legacy?["osVersionNumber"]) as? String ?? ""
            var issues = [String]()
            let connected = (conn?["state"] ?? conn?["tunnelState"]) as? String
            if ["disconnected", "unavailable"].contains(connected ?? "") { issues.append("offline") }
            if (conn?["pairingState"] as? String) != "paired" { issues.append("pairing") }
            if (state?["developerModeStatus"] ?? legacy?["developerModeStatus"]) as? String == "disabled" {
                issues.append("developer")
            }
            if (state?["ddiServicesAvailable"] ?? legacy?["ddiServicesAvailable"]) as? Bool == false {
                issues.append("diskImage")
            }
            if state?["locked"] as? Bool == true { issues.append("locked") }
            return .init(kind: .ios, name: name, address: id, state: issues.isEmpty ? "ready" : "unavailable",
                         version: version, issues: issues)
        }
    }

    static func validName(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 180 && value.first != "-" && !value.contains("..")
            && value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                || (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    static func virtualDevices(_ text: String) -> [MobileTarget] {
        text.split(whereSeparator: \.isNewline).map(String.init).filter(validName).map {
            .init(kind: .avd, name: $0, address: $0, state: "stopped")
        }
    }

    static func android(_ text: String) -> [MobileTarget] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 2, ["device", "offline", "unauthorized", "authorizing"].contains(fields[1]) else { return nil }
            let serial = fields[0]
            guard serial.first != "-", serial.utf8.count <= 256,
                  serial.utf8.allSatisfy({ $0 >= 33 && $0 < 127 }) else { return nil }
            let transport = fields.first { $0.hasPrefix("transport_id:") }.flatMap { UInt64($0.dropFirst(13)) }.map(String.init)
            let model = fields.first { $0.hasPrefix("model:") }.map { $0.dropFirst(6).replacingOccurrences(of: "_", with: " ") }
            let emulator = serial.hasPrefix("emulator-") && UInt16(serial.dropFirst(9)) != nil
            let issues: [String] = switch fields[1] {
            case "device": []
            case "offline": ["offline"]
            default: ["unauthorized"]
            }
            return .init(kind: emulator ? .emulator : .android, name: model ?? (emulator ? serial : "Android"),
                         address: serial, state: issues.isEmpty ? "ready" : "unavailable",
                         issues: issues, transport: transport)
        }
    }

    static func ordered(_ rows: [MobileTarget]) -> [MobileTarget] {
        var seen = Set<String>()
        return rows.filter { seen.insert($0.key).inserted }.sorted { a, b in
            let left = a.info, right = b.info
            if left.kind != right.kind { return left.kind.rawValue < right.kind.rawValue }
            if left.version != right.version { return left.version.compare(right.version, options: .numeric) == .orderedDescending }
            return (left.name, a.address) < (right.name, b.address)
        }
    }
}
