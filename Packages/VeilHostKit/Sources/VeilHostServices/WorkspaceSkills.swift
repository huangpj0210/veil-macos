import Foundation
import VeilProtocol
import VeilProviders

/// Discovers repository/workspace-local Skill packages without mutating or
/// installing them into isolated agent homes.
enum WorkspaceSkills {
    static let maxPackageBytes = 512 * 1024

    static var candidateRelativeDirectories: [String] {
        var dirs = [".agents/skills"]
        var seen: Set<String> = [".agents/skills"]
        let extra = AgentIsolation.profiles.values.map(\.skillDirectory).sorted() + [".gemini/skills"]
        for dir in extra where !dir.isEmpty && seen.insert(dir).inserted {
            dirs.append(dir)
        }
        return dirs
    }

    static func discover(in workspacePath: String, maxSkills: Int = 128) -> [VPWorkspaceSkill] {
        guard maxSkills > 0 else { return [] }
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: workspacePath).standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = rootURL.path
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: rootPath, isDirectory: &rootIsDir), rootIsDir.boolValue else { return [] }

        var results: [VPWorkspaceSkill] = []
        var seenNames: Set<String> = []

        for relDir in candidateRelativeDirectories {
            let dirURL = rootURL.appendingPathComponent(relDir).standardizedFileURL.resolvingSymlinksInPath()
            guard dirURL.path.hasPrefix(rootPath + "/"),
                  let dirAttrs = try? fm.attributesOfItem(atPath: dirURL.path),
                  dirAttrs[.type] as? FileAttributeType == .typeDirectory,
                  let children = try? fm.contentsOfDirectory(atPath: dirURL.path).sorted() else {
                continue
            }

            for childName in children {
                guard !childName.hasPrefix(".") else { continue }
                let childURL = dirURL.appendingPathComponent(childName).standardizedFileURL
                let resolvedChild = childURL.resolvingSymlinksInPath()
                guard resolvedChild.path.hasPrefix(rootPath + "/"),
                      let childAttrs = try? fm.attributesOfItem(atPath: resolvedChild.path),
                      childAttrs[.type] as? FileAttributeType == .typeDirectory else {
                    continue
                }

                let skillFile = resolvedChild.appendingPathComponent("SKILL.md")
                let resolvedFile = skillFile.resolvingSymlinksInPath()
                guard resolvedFile.path.hasPrefix(rootPath + "/"),
                      let fileAttrs = try? fm.attributesOfItem(atPath: resolvedFile.path),
                      fileAttrs[.type] as? FileAttributeType == .typeRegular,
                      let size = fileAttrs[.size] as? Int, size <= maxPackageBytes,
                      let text = try? String(contentsOf: resolvedFile, encoding: .utf8) else {
                    continue
                }

                let name: String
                let summary: String
                if let parsed = SkillPackages.parseFrontmatter(text) {
                    name = parsed.name
                    summary = String(parsed.summary.prefix(1000))
                } else if childName.wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9_.-]{0,99}/) != nil {
                    name = childName
                    summary = ""
                } else {
                    continue
                }

                guard seenNames.insert(name.lowercased()).inserted else { continue }
                results.append(.with {
                    $0.name = name
                    $0.summary = summary
                    $0.relativePath = "\(relDir)/\(childName)"
                })
                if results.count >= maxSkills { return results }
            }
        }
        return results
    }
}
