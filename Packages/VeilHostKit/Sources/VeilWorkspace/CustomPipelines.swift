import Foundation

/// Checked-in custom pipeline specification loaded from `.veil/pipelines/*.json` (MA-45).
public struct CustomPipelineSpec: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var description: String?
    public var stages: [String]
    public var verifyCommand: String?

    public init(id: String, name: String, description: String? = nil, stages: [String], verifyCommand: String? = nil) {
        self.id = id
        self.name = name
        self.description = description
        self.stages = stages
        self.verifyCommand = verifyCommand
    }
}

public enum CustomPipelineLoader {
    private static let maxFileBytes = 262_144

    /// Scans `<projectRoot>/.veil/pipelines/*.json` for valid pipeline definitions (MA-45).
    /// Rejects symlinks escaping `projectRoot`, oversized files, and invalid IDs or empty stage lists.
    public static func loadAll(projectRoot: String) -> [CustomPipelineSpec] {
        guard let canonicalRoot = PathTools.canonical(projectRoot) else { return [] }
        let dirPath = (canonicalRoot as NSString).appendingPathComponent(".veil/pipelines")
        guard let canonicalDir = PathTools.canonical(dirPath),
              isInside(canonicalDir, root: canonicalRoot) else {
            return []
        }

        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: canonicalDir) else { return [] }

        let decoder = JSONDecoder()
        var byID: [String: CustomPipelineSpec] = [:]
        for entry in entries.sorted() where entry.lowercased().hasSuffix(".json") {
            let fullPath = (canonicalDir as NSString).appendingPathComponent(entry)
            guard let resolved = PathTools.canonical(fullPath),
                  isInside(resolved, root: canonicalRoot),
                  let values = try? URL(fileURLWithPath: resolved).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize, size <= maxFileBytes,
                  let data = fm.contents(atPath: resolved),
                  var spec = try? decoder.decode(CustomPipelineSpec.self, from: data) else {
                continue
            }

            spec.id = spec.id.trimmingCharacters(in: .whitespacesAndNewlines)
            spec.name = spec.name.trimmingCharacters(in: .whitespacesAndNewlines)
            spec.stages = spec.stages
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !spec.id.isEmpty,
                  !spec.name.isEmpty,
                  !spec.stages.isEmpty,
                  !spec.id.contains("/"),
                  !spec.id.contains("..") else {
                continue
            }
            if byID[spec.id] == nil {
                byID[spec.id] = spec
            }
        }
        return byID.values.sorted { ($0.id, $0.name) < ($1.id, $1.name) }
    }

    private static func isInside(_ path: String, root: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
    }
}
