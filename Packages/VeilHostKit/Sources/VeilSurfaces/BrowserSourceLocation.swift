import Foundation

/// BRW-04. A development server can suggest a file, never grant access to it.
/// Only return a workspace-relative location. No file contents are read.
enum BrowserSourceLocation {
    static func eligible(_ raw: String) -> Bool {
        guard let url = URL(string: raw), let host = url.host,
              url.scheme == "http" || url.scheme == "https" else { return false }
        return BrowserService.isLoopbackHost(host)
    }

    static func resolve(_ marker: String, workspace: String) -> String? {
        guard !marker.isEmpty, marker.utf8.count <= 1024,
              workspace.hasPrefix("/"), workspace != "/",
              marker.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              !marker.contains(where: { "\\\u{60}<>?#".contains($0) }) else { return nil }
        let fields = marker.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...3).contains(fields.count), let first = fields.first else { return nil }
        var suffix = ""
        for (index, field) in fields.dropFirst().enumerated() {
            guard !field.isEmpty, field.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let value = Int(field), value <= 10_000_000, index > 0 || value > 0 else { return nil }
            suffix += ":\(value)"
        }
        var path = String(first)
        if path.hasPrefix("/@fs/") { path.removeFirst(path.hasPrefix("/@fs//") ? 5 : 4) }
        if path.hasPrefix("./") { path.removeFirst(2) }
        let root = URL(fileURLWithPath: workspace, isDirectory: true)
        let canonical = root.resolvingSymlinksInPath().path
        guard canonical != "/" else { return nil }
        if path.hasPrefix("/") {
            if let prefix = [root.path + "/", canonical + "/"].first(where: { path.hasPrefix($0) }) {
                path.removeFirst(prefix.count)
            } else if path.hasPrefix("/src/") {
                path.removeFirst()
            } else { return nil }
        }
        guard valid(path) else { return nil }
        let url = root.appendingPathComponent(path).resolvingSymlinksInPath()
        guard url.path.hasPrefix(canonical + "/"),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        let relative = String(url.path.dropFirst(canonical.count + 1))
        guard valid(relative) else { return nil }
        return path + suffix
    }

    private static func valid(_ path: String) -> Bool {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains(where: { $0.isEmpty || $0.hasPrefix(".") }) else { return false }
        return ["astro", "vue", "svelte", "ts", "tsx", "js", "jsx", "mjs", "html", "htm", "mdx", "md"]
            .contains((path as NSString).pathExtension.lowercased())
    }
}
