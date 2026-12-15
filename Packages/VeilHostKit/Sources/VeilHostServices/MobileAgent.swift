import Foundation
import VeilEngine
import VeilProtocol
import VeilSurfaces
import VeilWorkspace

/// A project file may narrow access. It cannot grant access to a simulator:
/// only a local action in the viewer can create the short-lived grant.
struct MobilePermission: Equatable, Sendable {
    let thread: ThreadID
    let instance: InstanceID

    static func resolve(thread: ThreadID, session: SessionID?, processor: CommandProcessor, store: EngineStore) async throws -> Self {
        let (instance, root) = try await processor.read { state -> (InstanceID, String?) in
            guard let row = state.threads[thread], row.lifecycle != .archived,
                  row.delegation?.role.readOnly != true, row.pipeline == nil else { throw DomainError(VPErrorCode.notAuthorized) }
            if let session {
                guard let active = row.activeTurnID, let turn = state.turns[active],
                      turn.status.isActive, turn.sessionID == session, turn.role?.readOnly != true,
                      turn.selection.instance == row.selection.instance else { throw DomainError(VPErrorCode.notAuthorized) }
            }
            return (row.selection.instance, row.projectID.flatMap { state.projects[$0]?.rootPath })
        }
        let host = SurfaceAccessStore(store: store).modes().device
        let configured = root.flatMap { ProjectConfig.load(projectRoot: $0)?.device?.access }
        let project = SurfaceAccessMode(configured)
        guard (configured == nil || project != nil),
              SurfaceAccessResolution.resolve(host: host, project: project) != .deny else {
            throw DomainError(VPErrorCode.notAuthorized)
        }
        return Self(thread: thread, instance: instance)
    }
}

struct MobileGrant: Sendable {
    let permission: MobilePermission
    let isPhysical: Bool
    let id = UUID()
    let expires = ContinuousClock.now + .seconds(15 * 60)
    var lastFrame: MobileLease?

    init(permission: MobilePermission, isPhysical: Bool = false) {
        self.permission = permission
        self.isPhysical = isPhysical
    }

    func allows(_ caller: MobilePermission, now: ContinuousClock.Instant = .now) -> Bool {
        permission == caller && now < expires
    }
}

extension HostToolDispatcher {
    func mobileTool(_ name: String, _ arguments: JSON, _ thread: ThreadID, _ session: SessionID?) async -> HostToolResult {
        guard let mobiles, let session else { return errorResult("device_not_allowed") }
        do {
            let caller = try await MobilePermission.resolve(thread: thread, session: session, processor: processor, store: store)
            if name == "veil_device_list" {
                let devices = await mobiles.accessible(caller)
                return jsonResult(["ok": true, "devices": .array(devices)])
            }
            guard let id = arguments["id"]?.string else { return errorResult("invalid_arguments") }
            let (token, result) = try await mobiles.agentCall(caller, id: id, tool: name, arguments: arguments)
            // Surface settings, turn ownership and human control can all
            // change while a device command is executing. Recheck at return.
            guard try await MobilePermission.resolve(thread: thread, session: session, processor: processor, store: store) == caller,
                  await mobiles.current(id: id, token: token, caller: caller) else {
                return errorResult("control_taken_over")
            }
            return result
        } catch let error as DomainError {
            return errorResult(error.code == VPErrorCode.notAuthorized ? "device_not_allowed_or_taken_over" : error.code)
        } catch {
            return errorResult("device_unavailable")
        }
    }
}

enum MobileInput {
    static func parse(_ args: JSON, grant: MobileGrant) throws -> VPMobileAction {
        let invalid = DomainError(VPErrorCode.invalidArgument)
        guard let frame = args["frame_id"]?.string, let lease = grant.lastFrame,
              lease.frame == frame, lease.expires > .now, let action = args["action"]?.string else { throw invalid }
        var input = VPMobileAction()
        input.operation = switch action {
        case "tap": .tap
        case "swipe": .swipe
        case "back": .back
        case "home": .home
        case "recents": .recents
        case "text": .text
        case "launch": .launch
        case "terminate": .terminate
        default: throw invalid
        }
        func coordinate(_ key: String) throws -> UInt32 {
            guard let n = args[key]?.double, let value = UInt32(exactly: n) else { throw invalid }
            return value
        }
        input.argument = args["argument"]?.string ?? ""
        if input.operation == .tap || input.operation == .swipe {
            input.x = try coordinate("x")
            input.y = try coordinate("y")
            if input.operation == .swipe {
                input.endX = try coordinate("end_x")
                input.endY = try coordinate("end_y")
                input.durationMs = args["duration_ms"] == nil ? 300 : try coordinate("duration_ms")
            }
        }
        return input
    }
}

/// Android's dump can contain an arbitrary app's UI. Keep a bounded set of
/// display properties, never parse DTDs or include password nodes.
final class MobileHierarchy: NSObject, XMLParserDelegate {
    private(set) var nodes = [JSON]()
    private var hiddenDepth = 0

    static func parse(_ data: Data) throws -> [JSON] {
        guard data.count <= 2 << 20, let text = String(data: data, encoding: .utf8),
              !text.contains("<!"), let start = text.range(of: "<hierarchy"),
              let end = text.range(of: "</hierarchy>"), start.lowerBound < end.lowerBound else {
            throw DomainError(VPErrorCode.mobileActionFailed)
        }
        let parser = XMLParser(data: Data(text[start.lowerBound..<end.upperBound].utf8))
        let reader = MobileHierarchy()
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse() else { throw DomainError(VPErrorCode.mobileActionFailed) }
        return reader.nodes
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        if hiddenDepth > 0 || attributes["password"] == "true" { hiddenDepth += 1; return }
        guard name == "node", nodes.count < 300 else { return }
        var props = [String: JSON]()
        for key in ["text", "content-desc", "class", "bounds", "clickable", "resource-id"] {
            if let value = attributes[key], !value.isEmpty { props[key] = JSON(String(value.prefix(200))) }
        }
        nodes.append(.object(props))
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if hiddenDepth > 0 { hiddenDepth -= 1 }
    }
}
