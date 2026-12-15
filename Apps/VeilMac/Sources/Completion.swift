import AppKit
import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

/// A thread referenced with `@thread` (THR-04): the agent gets a compact
/// brief on it ahead of the message.
typealias ComposerThreadRef = DraftThreadRef

/// What triggered the completion panel (`@`, `/`, or `$`).
enum CompletionTrigger: Equatable { case at, slash, dollar }

/// Where a `/` or `$` completion entry came from.
enum SlashEntrySource: Equatable {
    case projectSkill
    case addedSkill
    case builtinSkill
    case builtinCommand
}

enum CompletionTokenScanner {
    static func scan(string: NSString, cursor: Int) -> (trigger: CompletionTrigger, token: NSRange, query: String)? {
        guard cursor <= string.length else { return nil }
        // `/` slash command at offset 0 before any whitespace (THR-10).
        if cursor > 0, string.character(at: 0) == 47 {
            var hasSpace = false
            for i in 1..<cursor {
                if let scalar = UnicodeScalar(string.character(at: i)), CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    hasSpace = true
                    break
                }
            }
            if !hasSpace {
                let token = NSRange(location: 0, length: cursor)
                let query = string.substring(with: NSRange(location: 1, length: cursor - 1))
                return (.slash, token, query)
            }
        }
        var index = cursor
        while index > 0 {
            let char = string.character(at: index - 1)
            if char == 64 || char == 36 { // '@' or '$'
                let atStart = index - 1 == 0
                let previous = atStart ? nil : UnicodeScalar(string.character(at: index - 2)).map { Character($0) }
                let boundary = previous.map { char == 64 ? TeamPlan.isMentionBoundary($0) : $0.isWhitespace } ?? false
                if atStart || boundary {
                    let trigger: CompletionTrigger = char == 64 ? .at : .dollar
                    if trigger == .dollar {
                        // Structured skill invocation is leading-only in the provider
                        // input mapping; a mid-sentence `$name` is ordinary text.
                        var before = index - 1
                        var leadingOnly = true
                        while before > 0 {
                            guard let scalar = UnicodeScalar(string.character(at: before - 1)),
                                  CharacterSet.whitespacesAndNewlines.contains(scalar) else {
                                leadingOnly = false
                                break
                            }
                            before -= 1
                        }
                        guard leadingOnly else { break }
                    }
                    let token = NSRange(location: index - 1, length: cursor - index + 1)
                    let query = string.substring(with: NSRange(location: token.location + 1, length: token.length - 1))
                    return (trigger, token, query)
                }
                break
            }
            if let scalar = UnicodeScalar(char), CharacterSet.whitespacesAndNewlines.contains(scalar) { break }
            index -= 1
        }
        return nil
    }
}

/// One row in the `@` or `/` completion panel.
enum CompletionItem: Identifiable {
    case file(path: String)
    case thread(id: String, title: String, driver: String)
    case browserPage(surfaceID: String, label: String, title: String, url: String)
    case role(VPRoleProfile)
    /// A team member to address with `@` (MA-50).
    case member(VPTeamMember)
    case model(row: ModelPickerRow)
    case command(name: String, detail: String, inputHint: String, appendSpace: Bool, source: SlashEntrySource)

    var id: String {
        switch self {
        case let .file(path): "file\t\(path)"
        case let .thread(id, _, _): "thread\t\(id)"
        case let .browserPage(surfaceID, _, _, _): "browser\t\(surfaceID)"
        case let .role(role): "role\t\(role.id)"
        case let .member(member): "member\t\(member.id)"
        case let .model(row): "model\t\(row.id)"
        case let .command(name, _, _, _, source): "command\t\(source)\t\(name)"
        }
    }
}

enum CompletionKey { case up, down, accept, cancel }

/// Resolves `/` and `$` completion entries for the selected agent instance and project,
/// separating project-local skills, user-added skills, and built-in skills/commands.
enum SlashCompletionResolver {
    static func resolve(trigger: CompletionTrigger = .slash, query: String, inThread: Bool,
                        projectID: String? = nil, provider: VPProviderInstance?,
                        library: VPAgentLibrary, libraryLoaded: Bool,
                        workspaceSkills: [VPWorkspaceSkill] = [])
        -> (projectSkills: [CompletionItem], addedSkills: [CompletionItem], commands: [CompletionItem]) {
        let lowered = query.lowercased()
        let instanceID = provider?.id
        let envSupportsSkills: Bool = if let instanceID, libraryLoaded {
            library.environments.first(where: { $0.instanceID == instanceID })?.skills == true
        } else {
            instanceID != nil
        }

        let prefix = trigger == .dollar ? "" : (provider?.capabilities.skillCommandPrefix ?? "")
        var claimedNames: Set<String> = []

        var projectEntries: [(name: String, detail: String, inputHint: String, appendSpace: Bool, source: SlashEntrySource)] = []
        for skill in workspaceSkills {
            let rawName = skill.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawName.isEmpty else { continue }
            let commandName = prefix.isEmpty ? rawName : "\(prefix)\(rawName)"
            guard claimedNames.insert(rawName.lowercased()).inserted else { continue }
            claimedNames.insert(commandName.lowercased())
            let detail = skill.summary.isEmpty ? skill.relativePath : skill.summary
            projectEntries.append((commandName, detail, skill.relativePath, true, .projectSkill))
        }

        var addedEntries: [(name: String, detail: String, inputHint: String, appendSpace: Bool, source: SlashEntrySource)] = []
        if let instanceID, envSupportsSkills {
            for skill in library.skills where skill.isEnabled(forProject: projectID) && !skill.excludedInstances.contains(instanceID) {
                let rawName = skill.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawName.isEmpty else { continue }
                let commandName = prefix.isEmpty ? rawName : "\(prefix)\(rawName)"
                guard claimedNames.insert(rawName.lowercased()).inserted else { continue }
                claimedNames.insert(commandName.lowercased())
                addedEntries.append((commandName, skill.summary, "", true, .addedSkill))
            }
        }

        var builtinEntries: [(name: String, detail: String, inputHint: String, appendSpace: Bool, source: SlashEntrySource)] = []
        var seenBuiltins: Set<String> = []
        let canCompact = trigger == .slash && inThread && provider?.capabilities.compaction == true
        for command in provider?.slashCommands ?? [] {
            if trigger == .dollar, command.kind != .skill { continue }
            let trimmed = command.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
            guard !normalized.isEmpty else { continue }
            let key = normalized.lowercased()
            if claimedNames.contains(key) || !seenBuiltins.insert(key).inserted { continue }
            if key == "compact" {
                guard canCompact else { continue }
                let detail = command.description_p.isEmpty ? String(localized: "completion.command.compact") : command.description_p
                builtinEntries.append((normalized, detail, command.inputHint, false, .builtinCommand))
                continue
            }
            let source: SlashEntrySource = command.kind == .skill ? .builtinSkill : .builtinCommand
            builtinEntries.append((normalized, command.description_p, command.inputHint, true, source))
        }
        if canCompact, !seenBuiltins.contains("compact"), !claimedNames.contains("compact") {
            builtinEntries.append(("compact", String(localized: "completion.command.compact"), "", false, .builtinCommand))
        }

        func filterAndSort(_ list: [(name: String, detail: String, inputHint: String, appendSpace: Bool, source: SlashEntrySource)])
            -> [CompletionItem] {
            list.filter { entry in
                lowered.isEmpty
                    || entry.name.lowercased().contains(lowered)
                    || entry.detail.lowercased().contains(lowered)
                    || entry.inputHint.lowercased().contains(lowered)
            }
            .sorted { a, b in
                let ap = !lowered.isEmpty && a.name.lowercased().hasPrefix(lowered)
                let bp = !lowered.isEmpty && b.name.lowercased().hasPrefix(lowered)
                if ap != bp { return ap }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            .prefix(50)
            .map { .command(name: $0.name, detail: $0.detail, inputHint: $0.inputHint, appendSpace: $0.appendSpace, source: $0.source) }
        }

        let project = filterAndSort(projectEntries)
        let added = Array(filterAndSort(addedEntries).prefix(max(0, 50 - project.count)))
        let remainingBudget = max(0, 50 - project.count - added.count)
        let builtins = Array(filterAndSort(builtinEntries).prefix(remainingBudget))
        return (project, added, builtins)
    }
}

/// What the `@` / `/` / `$` completion panel shows (THR-04, THR-10): workspace files,
/// other threads, live browser pages, models, or slash commands and skills.
/// Files are matched on the host; threads, models, and commands filter locally.
@MainActor @Observable
final class CompletionModel {
    var trigger: CompletionTrigger?
    /// Non-nil while the panel is open: the token text after `@`, `/`, or `$`.
    var query: String?
    var files: [String] = []
    var threads: [CompletionItem] = []
    var browserPages: [CompletionItem] = []
    var members: [CompletionItem] = []
    var roles: [CompletionItem] = []
    var models: [CompletionItem] = []
    var projectSkills: [CompletionItem] = []
    var addedSkills: [CompletionItem] = []
    var commands: [CompletionItem] = []
    var selection = 0

    var items: [CompletionItem] {
        (trigger == .slash || trigger == .dollar)
            ? projectSkills + addedSkills + commands
            : files.map { .file(path: $0) } + browserPages + members + threads + roles + models
    }
    var isOpen: Bool { query != nil }

    func move(_ delta: Int) {
        let count = items.count
        guard count > 0 else { return }
        selection = (selection + delta + count) % count
    }

    func clamp() {
        let count = items.count
        selection = count == 0 ? 0 : min(selection, count - 1)
    }
}

/// The panel itself: flat rows grouped under small section headers, the
/// selected row highlighted, nothing focusable — keys stay in the composer.
struct CompletionPanel: View {
    let model: CompletionModel
    var onSelect: ((Int) -> Void)? = nil

    private struct Row: Identifiable {
        let item: CompletionItem
        let index: Int
        var id: String { item.id }
    }

    private var rows: [(header: String?, rows: [Row])] {
        var result: [(String?, [Row])] = []
        var index = 0
        if model.trigger == .slash || model.trigger == .dollar {
            if !model.projectSkills.isEmpty {
                let rows = model.projectSkills.map { item -> Row in defer { index += 1 }; return Row(item: item, index: index) }
                result.append(("completion.section.project_skills", rows))
            }
            if !model.addedSkills.isEmpty {
                let rows = model.addedSkills.map { item -> Row in defer { index += 1 }; return Row(item: item, index: index) }
                result.append(("completion.section.added_skills", rows))
            }
            if !model.commands.isEmpty {
                let rows = model.commands.map { item -> Row in defer { index += 1 }; return Row(item: item, index: index) }
                let header = model.trigger == .dollar ? "completion.section.builtin_skills" : "completion.section.builtin_commands"
                result.append((header, rows))
            }
            return result
        }
        if !model.files.isEmpty {
            let rows = model.files.map { path -> Row in defer { index += 1 }; return Row(item: .file(path: path), index: index) }
            result.append(("completion.section.files", rows))
        }
        if !model.browserPages.isEmpty {
            let rows = model.browserPages.map { item -> Row in defer { index += 1 }; return Row(item: item, index: index) }
            result.append(("completion.section.browser_pages", rows))
        }
        if !model.members.isEmpty {
            let rows = model.members.map { item -> Row in defer { index += 1 }; return Row(item: item, index: index) }
            result.append(("completion.section.members", rows))
        }
        if !model.threads.isEmpty {
            let rows = model.threads.map { item -> Row in defer { index += 1 }; return Row(item: item, index: index) }
            result.append(("completion.section.threads", rows))
        }
        if !model.roles.isEmpty {
            let rows = model.roles.map { item -> Row in defer { index += 1 }; return Row(item: item, index: index) }
            result.append(("orchestration.roles", rows))
        }
        if !model.models.isEmpty {
            let rows = model.models.map { item -> Row in defer { index += 1 }; return Row(item: item, index: index) }
            result.append(("completion.section.models", rows))
        }
        return result
    }

    static let rowHeight: CGFloat = 26
    static let headerHeight: CGFloat = 20

    static func height(for model: CompletionModel) -> CGFloat {
        let sections: Int
        if model.trigger == .slash || model.trigger == .dollar {
            sections = (model.projectSkills.isEmpty ? 0 : 1) + (model.addedSkills.isEmpty ? 0 : 1) + (model.commands.isEmpty ? 0 : 1)
        } else {
            var count = 0
            if !model.files.isEmpty { count += 1 }
            if !model.browserPages.isEmpty { count += 1 }
            if !model.members.isEmpty { count += 1 }
            if !model.threads.isEmpty { count += 1 }
            if !model.roles.isEmpty { count += 1 }
            if !model.models.isEmpty { count += 1 }
            sections = count
        }
        let rows = model.items.count
        guard rows > 0 else { return 60 }
        return min(CGFloat(rows) * rowHeight + CGFloat(sections) * headerHeight + 12, 320)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if model.items.isEmpty {
                        Text("completion.empty")
                            .font(.system(size: 12.5))
                            .foregroundStyle(VeilTheme.tertiaryText)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                    }
                    ForEach(rows, id: \.header) { section in
                        if let header = section.header {
                            Text(LocalizedStringKey(header))
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(VeilTheme.tertiaryText)
                                .padding(.horizontal, 12)
                                .padding(.top, 8)
                                .frame(height: Self.headerHeight, alignment: .bottom)
                        }
                        ForEach(section.rows) { row in
                            CompletionRow(item: row.item, commandPrefix: model.trigger == .dollar ? "$" : "/", selected: row.index == model.selection)
                                .frame(height: Self.rowHeight)
                                .id(row.index)
                                .onTapGesture { onSelect?(row.index) }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .onChange(of: model.selection) { _, selected in
                proxy.scrollTo(selected, anchor: .center)
            }
        }
        .frame(width: 340)
    }
}

private struct CompletionRow: View {
    let item: CompletionItem
    let commandPrefix: String
    let selected: Bool

    var body: some View {
        HStack(spacing: 8) {
            switch item {
            case let .file(path):
                Image(systemName: "doc")
                Text(verbatim: (path as NSString).lastPathComponent).lineLimit(1)
                Text(verbatim: (path as NSString).deletingLastPathComponent)
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .truncationMode(.head)
            case let .thread(_, title, driver):
                Image(systemName: "bubble.left.and.bubble.right")
                Text(verbatim: title).lineLimit(1)
                Text(verbatim: VeilLabels.driver(driver))
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .font(.system(size: 11))
            case let .browserPage(_, label, title, url):
                Image(systemName: "globe")
                Text(verbatim: title.isEmpty ? label : "\(label) · \(title)").lineLimit(1)
                Text(verbatim: url)
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .truncationMode(.middle)
            case let .role(role):
                Image(systemName: "person.2")
                Text(verbatim: role.name.isEmpty ? role.id : role.name).lineLimit(1)
                Spacer()
                Text(verbatim: role.selection.model).foregroundStyle(.secondary).lineLimit(1)
            case let .member(member):
                MemberAvatarView(member.author, size: 18)
                Text(verbatim: "@\(member.name)").lineLimit(1)
                if !member.duty.isEmpty {
                    Text(verbatim: member.duty)
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .font(.system(size: 11))
                        .lineLimit(1)
                }
            case let .model(row):
                Image(systemName: "cpu")
                Text(verbatim: row.model?.displayName ?? VeilLabels.instance(row.provider)).lineLimit(1)
                Text(verbatim: VeilLabels.instance(row.provider))
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .font(.system(size: 11))
            case let .command(name, detail, inputHint, _, source):
                let icon = switch source {
                case .projectSkill: "folder"
                case .addedSkill: "puzzlepiece.extension"
                case .builtinSkill: "sparkles"
                case .builtinCommand: "slash.circle"
                }
                Image(systemName: icon)
                Text(verbatim: "\(commandPrefix)\(name)").lineLimit(1)
                let note = detail.isEmpty ? inputHint : detail
                if !note.isEmpty {
                    Text(verbatim: note)
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .font(.system(size: 11))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
        }
        .font(.system(size: 12.5))
        .foregroundStyle(VeilTheme.primaryText)
        .padding(.horizontal, 12)
        .background(selected ? VeilTheme.accent.opacity(0.18) : .clear)
        .contentShape(Rectangle())
    }
}
