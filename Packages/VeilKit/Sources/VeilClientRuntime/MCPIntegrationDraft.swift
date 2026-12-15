import Foundation
import VeilProtocol

/// An unsaved catalog configuration. Secret values belong only to the current
/// draft and the save request, never to the public server metadata.
public struct MCPIntegrationDraft {
    public let entry: VPMcpCatalogEntry
    public let existing: VPMcpServer?
    public var name: String
    public var enabled: Bool
    public var options: [String: String] = [:]
    public var secrets: [String: String] = [:]
    public var clearedKeys: Set<String> = []

    public init(entry: VPMcpCatalogEntry, existing: VPMcpServer? = nil) {
        self.entry = entry
        self.existing = existing
        name = existing?.name ?? entry.defaultName
        enabled = existing?.enabled ?? true
        for field in entry.fields where !field.isSecret {
            options[field.key] = existing?.compatOptions[field.key] ?? field.defaultValue
        }
    }

    public var visibleFields: [VPMcpCatalogField] {
        entry.fields.filter { $0.visibleWhenKey.isEmpty || options[$0.visibleWhenKey] == $0.visibleWhenValue }
    }

    private var visibleOptions: [String: String] {
        var result: [String: String] = [:]
        for field in visibleFields where !field.isSecret {
            let value = (options[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty { continue }
            // A saved service can omit a default. Preserve that representation
            // when editing so the host can keep using its saved key.
            if let existing, existing.compatOptions[field.key] == nil, value == field.defaultValue { continue }
            result[field.key] = value
        }
        return result
    }

    public func keepsSavedKey(_ key: String) -> Bool {
        guard let existing else { return false }
        return !clearedKeys.contains(key) && existing.secretKeys.contains(key)
            && existing.compatID == entry.compatID && existing.compatOptions == visibleOptions
    }

    public func request() -> VPLibraryRequest? {
        var item = existing ?? VPMcpServer()
        item.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !item.name.isEmpty else { return nil }
        item.enabled = enabled
        item.compatID = entry.compatID
        item.compatOptions = visibleOptions
        item.secretKeys = []
        var submitted: [String: String] = [:]
        for field in visibleFields {
            if field.isSecret {
                let value = (secrets[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty {
                    submitted[field.key] = value
                    item.secretKeys.append(field.key)
                } else if keepsSavedKey(field.key) {
                    item.secretKeys.append(field.key)
                } else if field.required {
                    return nil
                }
            } else if field.required && (options[field.key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return nil
            }
        }
        item.secretKeys.sort()
        return .with {
            $0.id = item.id
            $0.server = item
            $0.secrets = submitted
        }
    }
}
