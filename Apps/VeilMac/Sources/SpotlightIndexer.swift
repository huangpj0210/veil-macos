import CoreSpotlight
import Foundation
import UniformTypeIdentifiers
import VeilProtocol

enum SpotlightTarget: Equatable {
    case thread(String)
    case project(String)
}

/// Indexes local Veil threads and projects for macOS Spotlight search and quick reopening (MAC-09).
@MainActor enum SpotlightIndexer {
    static let domainIdentifier = "com.veildawn.veil.thread"
    static let projectDomainIdentifier = "com.veildawn.veil.project"
    static let threadPrefix = "thread:"
    static let projectPrefix = "project:"

    static func index(threads: [VPThreadSummary], projects: [String: VPProject]) {
        let threadItems: [CSSearchableItem] = threads
            .filter { $0.lifecycle != .archived }
            .prefix(200)
            .map { thread in
                let attrs = CSSearchableItemAttributeSet(contentType: .text)
                let title = thread.title.isEmpty ? thread.id : thread.title
                attrs.title = title
                if let project = projects[thread.projectID] {
                    attrs.contentDescription = project.name
                } else if !thread.branch.isEmpty {
                    attrs.contentDescription = thread.branch
                }
                attrs.keywords = [projects[thread.projectID]?.name, thread.branch, thread.id].compactMap { value in
                    guard let value, !value.isEmpty else { return nil }
                    return value
                }
                attrs.contentModificationDate = Date(timeIntervalSince1970: Double(thread.updatedAtMs) / 1000)
                return CSSearchableItem(
                    uniqueIdentifier: "\(threadPrefix)\(thread.id)",
                    domainIdentifier: domainIdentifier,
                    attributeSet: attrs
                )
            }

        let projectItems: [CSSearchableItem] = projects.values
            .sorted { $0.name < $1.name }
            .prefix(100)
            .map { project in
                let attrs = CSSearchableItemAttributeSet(contentType: .folder)
                attrs.title = project.name
                attrs.contentDescription = project.rootPath
                attrs.keywords = [project.name, project.rootPath, project.id].filter { !$0.isEmpty }
                return CSSearchableItem(
                    uniqueIdentifier: "\(projectPrefix)\(project.id)",
                    domainIdentifier: projectDomainIdentifier,
                    attributeSet: attrs
                )
            }

        Task { @MainActor in
            let index = CSSearchableIndex.default()
            try? await index.deleteSearchableItems(withDomainIdentifiers: [domainIdentifier, projectDomainIdentifier])
            let combined = threadItems + projectItems
            guard !combined.isEmpty else { return }
            try? await index.indexSearchableItems(combined)
        }
    }

    static func target(from userActivity: NSUserActivity) -> SpotlightTarget? {
        guard userActivity.activityType == CSSearchableItemActionType,
              let identifier = userActivity.userInfo?[CSSearchableItemActivityIdentifier] as? String else {
            return nil
        }
        if identifier.hasPrefix(threadPrefix) {
            let id = String(identifier.dropFirst(threadPrefix.count))
            return id.isEmpty ? nil : .thread(id)
        }
        if identifier.hasPrefix(projectPrefix) {
            let id = String(identifier.dropFirst(projectPrefix.count))
            return id.isEmpty ? nil : .project(id)
        }
        return nil
    }
}
