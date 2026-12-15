import Darwin
import Foundation

/// WS-08. Query listeners strictly within the supplied process trees. No
/// connection attempts or port probing. Revalidate identity after observation.
public enum LocalServices {
    public struct Listener: Hashable, Sendable {
        public let port: UInt16
        public let ipv6: Bool
    }

    public static func listeners(roots: Set<ProcessStamp>) async -> [Listener] {
        let processes = tree(roots: roots)
        guard !processes.isEmpty else { return [] }
        let selection = processes.keys.sorted().map(String.init).joined(separator: ",")
        guard let result = try? await CommandRunner.run(
            "/usr/sbin/lsof", ["-nP", "-a", "-p", selection, "-iTCP", "-sTCP:LISTEN", "-Fptn"],
            environment: ["LC_ALL": "C"], timeout: .seconds(3)
        ) else { return [] }
        let current = tree(roots: roots)
        let stillOwned = Set(processes.compactMap { current[$0.key] == $0.value ? $0.key : nil })
        return parse(result.stdout, owned: stillOwned)
    }

    static func parse(_ output: String, owned: Set<Int32>) -> [Listener] {
        var accepted = false
        var ipv6 = false
        var found = Set<Listener>()
        for field in output.split(separator: "\n") {
            switch field.first {
            case "p":
                accepted = Int32(field.dropFirst()).map(owned.contains) == true
                ipv6 = false
            case "t": ipv6 = field == "tIPv6"
            case "n" where accepted:
                guard let colon = field.lastIndex(of: ":"), let port = UInt16(field[field.index(after: colon)...]), port > 0 else { continue }
                let address = String(field[field.index(after: field.startIndex)..<colon])
                guard ["127.0.0.1", "0.0.0.0", "*", "[::1]", "[::]"].contains(address) else { continue }
                found.insert(Listener(port: port, ipv6: address == "*" ? ipv6 : address.hasPrefix("[")))
            default: break
            }
        }
        return found.sorted { ($0.port, $0.ipv6 ? 1 : 0) < ($1.port, $1.ipv6 ? 1 : 0) }
    }

    private static func tree(roots: Set<ProcessStamp>) -> [Int32: ProcessStamp] {
        var result = [Int32: ProcessStamp]()
        var pending = Array(roots)
        while let root = pending.popLast(), result.count < 512 {
            guard root.pid > 1, result[root.pid] == nil, root.isAlive else { continue }
            result[root.pid] = root
            var buffer = [Int32](repeating: 0, count: 512)
            let count = buffer.withUnsafeMutableBytes { proc_listchildpids(root.pid, $0.baseAddress, Int32($0.count)) }
            guard count > 0, root.isAlive else { continue }
            for child in buffer.prefix(Int(count)) where child > 1 {
                var details = proc_bsdinfo()
                let size = Int32(MemoryLayout<proc_bsdinfo>.size)
                guard proc_pidinfo(child, PROC_PIDTBSDINFO, 0, &details, size) == size,
                      details.pbi_ppid == UInt32(root.pid) else { continue }
                pending.append(ProcessStamp(pid: child, startSeconds: details.pbi_start_tvsec, startMicros: details.pbi_start_tvusec))
            }
        }
        return result
    }
}
