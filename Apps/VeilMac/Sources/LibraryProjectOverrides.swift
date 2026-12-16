import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension VPSkill {
    var isActiveAnywhere: Bool {
        enabled || projectOverrides.values.contains(true)
    }

    func isEnabled(forProject projectID: String?) -> Bool {
        if let projectID, !projectID.isEmpty, let override = projectOverrides[projectID] {
            return override
        }
        return enabled
    }
}

extension VPMcpServer {
    var isActiveAnywhere: Bool {
        enabled || projectOverrides.values.contains(true)
    }

    func isEnabled(forProject projectID: String?) -> Bool {
        if let projectID, !projectID.isEmpty, let override = projectOverrides[projectID] {
            return override
        }
        return enabled
    }
}

extension VPBuiltinMcpPolicy {
    var isActiveAnywhere: Bool {
        enabled || projectOverrides.values.contains(true)
    }

    func isEnabled(forProject projectID: String?) -> Bool {
        if let projectID, !projectID.isEmpty, let override = projectOverrides[projectID] {
            return override
        }
        return enabled
    }
}

private enum ProjectOverrideChoice: Int, Hashable {
    case inherit = 0
    case forceEnable = 1
    case forceDisable = 2
}

struct ProjectOverridesEditor: View {
    let globalEnabled: Bool
    let overrides: [String: Bool]
    let projects: [VPProject]
    let disabled: Bool
    let onChange: ([String: Bool]) -> Void

    private var projectsByID: [String: VPProject] {
        Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0) })
    }

    private var sortedProjects: [VPProject] {
        let lookup = projectsByID
        return projects.sorted {
            $0.displayName(in: lookup).localizedStandardCompare($1.displayName(in: lookup)) == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("library.project_overrides.title")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                Text("library.project_overrides.subtitle")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if sortedProjects.isEmpty {
                Text("library.project_overrides.empty")
                    .font(.system(size: 12))
                    .foregroundStyle(VeilTheme.secondaryText)
            } else {
                VStack(spacing: 0) {
                    let lookup = projectsByID
                    ForEach(Array(sortedProjects.enumerated()), id: \.element.id) { index, project in
                        if index > 0 { Divider() }
                        projectRow(project, in: lookup)
                    }
                }
                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(VeilTheme.border))
            }
        }
    }

    private func choice(for projectID: String) -> ProjectOverrideChoice {
        switch overrides[projectID] {
        case .some(true): .forceEnable
        case .some(false): .forceDisable
        case .none: .inherit
        }
    }

    private func effectiveLabelKey(for projectID: String) -> LocalizedStringKey {
        let active = overrides[projectID] ?? globalEnabled
        return active ? "library.project_override.effective_on" : "library.project_override.effective_off"
    }

    private func projectRow(_ project: VPProject, in lookup: [String: VPProject]) -> some View {
        let effective = overrides[project.id] ?? globalEnabled
        let inheritKey: LocalizedStringKey = globalEnabled
            ? "library.project_override.inherit_on"
            : "library.project_override.inherit_off"
        let selection = Binding<ProjectOverrideChoice>(
            get: { choice(for: project.id) },
            set: { next in
                var updated = overrides
                switch next {
                case .inherit: updated.removeValue(forKey: project.id)
                case .forceEnable: updated[project.id] = true
                case .forceDisable: updated[project.id] = false
                }
                onChange(updated)
            }
        )

        return HStack(spacing: 12) {
            Image(systemName: "folder")
                .font(.system(size: 12.5))
                .foregroundStyle(VeilTheme.secondaryText)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: project.displayName(in: lookup))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                    mcpBadge(effectiveLabelKey(for: project.id), tint: effective ? VeilTheme.added : VeilTheme.secondaryText)
                }
                Text(verbatim: project.rootPath)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .help(Text(verbatim: project.rootPath))
            Spacer(minLength: 8)
            Picker("", selection: selection) {
                Text(inheritKey).tag(ProjectOverrideChoice.inherit)
                Text("library.project_override.enable").tag(ProjectOverrideChoice.forceEnable)
                Text("library.project_override.disable").tag(ProjectOverrideChoice.forceDisable)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 150)
            .disabled(disabled)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

extension HostStore {
    func workspaceSkills(threadID: String?, projectID: String?) async -> [VPWorkspaceSkill] {
        let tid = threadID ?? ""
        let pid = projectID ?? ""
        guard !tid.isEmpty || !pid.isEmpty else { return [] }
        do {
            let response: VPWorkspaceSkillListResponse = try await request(
                .skillWorkspaceList,
                VPWorkspaceSkillListRequest.with {
                    $0.threadID = tid
                    $0.projectID = pid
                }
            )
            return response.skills
        } catch {
            return []
        }
    }

    func inboundMCPStatus(includeToken: Bool = false) async throws -> VPInboundMcpStatus {
        try await request(
            .mcpInboundGet,
            VPInboundMcpRequest.with { $0.includeToken = includeToken }
        )
    }

    func setInboundMCPAccess(_ level: VPInboundMcpAccessLevel, includeToken: Bool = false) async throws -> VPInboundMcpStatus {
        try await request(
            .mcpInboundPut,
            VPInboundMcpRequest.with {
                $0.accessLevel = level
                $0.includeToken = includeToken
            }
        )
    }

    func rotateInboundMCPToken() async throws -> VPInboundMcpStatus {
        try await request(.mcpInboundRotate, VPInboundMcpRequest())
    }
}
