import Foundation
import VeilEngine
import VeilProtocol
import VeilProviders

/// Files submitted for import are data. Never run a script, traverse a link or
/// keep a reference to the caller's mutable source tree.
struct SkillPackages {
    let root: URL
    private let fm = FileManager.default
    private let marker = ".veil-skill-owner"
    private var invalid: DomainError { DomainError(VPErrorCode.invalidSkill) }

    func importPackage(_ path: String, id: String) throws -> VPSkill {
        guard path.hasPrefix("/") else { throw invalid }
        let source = URL(fileURLWithPath: path).standardizedFileURL
        let destination = root.appendingPathComponent(id)
        try AgentEnvironment.directory(root)
        let resolved = source.resolvingSymlinksInPath().path
        let library = root.resolvingSymlinksInPath().path
        guard resolved != "/", resolved != library, !library.hasPrefix(resolved + "/"),
              !fm.fileExists(atPath: destination.path),
              let dir = try? fm.attributesOfItem(atPath: source.path), dir[.type] as? FileAttributeType == .typeDirectory,
              let attrs = try? fm.attributesOfItem(atPath: source.appendingPathComponent("SKILL.md").path),
              attrs[.type] as? FileAttributeType == .typeRegular, (attrs[.size] as? Int ?? Int.max) <= 512 * 1024 else { throw invalid }
        do {
            try copy(source, to: destination)
            let text = try markdown(id)
            guard let parsed = Self.parseFrontmatter(text) else { throw invalid }
            return .with {
                $0.id = id; $0.name = parsed.name; $0.summary = String(parsed.summary.prefix(1000))
                $0.source = source.lastPathComponent; $0.sourcePath = resolved; $0.enabled = true
            }
        } catch {
            try? fm.removeItem(at: destination)
            throw invalid
        }
    }

    static func parseFrontmatter(_ rawText: String) -> (name: String, summary: String)? {
        let text = rawText.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = text.components(separatedBy: "\n")
        guard lines.first == "---", let end = lines.dropFirst().firstIndex(of: "---") else { return nil }
        func field(_ key: String) -> String {
            guard let i = lines[1..<end].firstIndex(where: { $0.hasPrefix(key + ":") }) else { return "" }
            let raw = lines[i].dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
            if [">", "|", ">-", "|-"].contains(raw) {
                return lines[(i+1)..<end].prefix { $0.hasPrefix(" ") || $0.isEmpty }
                    .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
            }
            return raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }
        let name = field("name"), summary = field("description")
        guard name.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]{0,99}/) != nil, !summary.isEmpty else { return nil }
        return (name, summary)
    }

    func markdown(_ id: String) throws -> String {
        let file = root.appendingPathComponent(id + "/SKILL.md")
        guard file.resolvingSymlinksInPath().standardizedFileURL.path == file.standardizedFileURL.path,
              let a = try? fm.attributesOfItem(atPath: file.path), a[.type] as? FileAttributeType == .typeRegular,
              (a[.size] as? Int ?? Int.max) <= 512 * 1024, let text = try? String(contentsOf: file, encoding: .utf8) else { throw invalid }
        return text
    }

    private func copy(_ source: URL, to target: URL) throws {
        var count = 0, remaining = 64 << 20
        func visit(_ src: URL, _ dst: URL, _ depth: Int) throws {
            count += 1
            guard depth <= 24, count <= 4096 else { throw invalid }
            let attrs = try fm.attributesOfItem(atPath: src.path)
            switch attrs[.type] as? FileAttributeType {
            case .typeDirectory:
                try fm.createDirectory(at: dst, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                for name in try fm.contentsOfDirectory(atPath: src.path) where name != ".git" && name != ".DS_Store" {
                    guard ![marker, ".env", "auth.json", ".credentials.json", "credentials.json", ".npmrc"].contains(name.lowercased()) else { throw invalid }
                    try visit(src.appendingPathComponent(name), dst.appendingPathComponent(name), depth + 1)
                }
            case .typeRegular:
                guard let size = attrs[.size] as? Int, size <= remaining else { throw invalid }
                remaining -= size
                try fm.copyItem(at: src, to: dst)
                guard try fm.attributesOfItem(atPath: dst.path)[.type] as? FileAttributeType == .typeRegular else { throw invalid }
                let mode = (attrs[.posixPermissions] as? Int ?? 0) & 0o111 == 0 ? 0o600 : 0o700
                try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: dst.path)
            default: throw invalid
            }
        }
        try visit(source, target, 0)
    }

    /// Only replace copies carrying our ownership marker. CLI-managed builtins
    /// and files created by the user in their independent environment survive.
    func project(_ skills: [VPSkill], into directory: URL) throws {
        try AgentEnvironment.directory(directory)
        let desired = Dictionary(uniqueKeysWithValues: skills.map { ($0.name, $0.id) })
        func owner(of entry: URL) -> String? {
            let tag = entry.appendingPathComponent(marker)
            guard let folder = try? fm.attributesOfItem(atPath: entry.path), folder[.type] as? FileAttributeType == .typeDirectory,
                  let attrs = try? fm.attributesOfItem(atPath: tag.path), attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.size] as? Int) == 36, let old = try? String(contentsOf: tag, encoding: .utf8),
                  UUID(uuidString: old) != nil else { return nil }
            return old
        }
        for entry in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            if let old = owner(of: entry), desired[entry.lastPathComponent] != old { try fm.removeItem(at: entry) }
        }
        for skill in skills {
            let dst = directory.appendingPathComponent(skill.name)
            if let attrs = try? fm.attributesOfItem(atPath: dst.path) {
                if attrs[.type] as? FileAttributeType == .typeSymbolicLink, !fm.fileExists(atPath: dst.path) {
                    try fm.removeItem(at: dst)
                } else {
                    guard owner(of: dst) == skill.id else { throw invalid }
                    continue
                }
            }
            let stage = directory.deletingLastPathComponent().appendingPathComponent(".veil-" + UUID().uuidString)
            defer { try? fm.removeItem(at: stage) }
            try copy(root.appendingPathComponent(skill.id), to: stage)
            try skill.id.write(to: stage.appendingPathComponent(marker), atomically: true, encoding: .utf8)
            try fm.moveItem(at: stage, to: dst)
        }
    }
}
