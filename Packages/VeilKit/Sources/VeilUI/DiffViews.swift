import SwiftUI
import VeilProtocol

public enum DiffLayout: String, CaseIterable, Sendable { case unified, split }

public struct DiffLineTarget: Equatable, Sendable {
    public var path: String
    public var side: String
    public var lineNumber: UInt32
    public var text: String

    public init(path: String, side: String, lineNumber: UInt32, text: String) {
        self.path = path
        self.side = side
        self.lineNumber = lineNumber
        self.text = text
    }
}

/// One visual row of a diff. Files are flattened into rows so a single lazy
/// stack virtualizes by file and by hunk (§16.2).
public enum DiffRow: Identifiable, Equatable, Sendable {
    case file(index: Int, file: VPDiffFile, expanded: Bool)
    case hunk(file: Int, hunk: Int, header: String)
    case line(file: Int, hunk: Int, line: Int, path: String, VPDiffLine, digits: Int)
    case pair(file: Int, hunk: Int, row: Int, path: String, left: VPDiffLine?, right: VPDiffLine?, digits: Int)
    case omitted(file: Int, path: String)
    case binary(file: Int)
    case unchanged(file: Int)

    public var id: String {
        switch self {
        case let .file(index, _, _): "f\(index)"
        case let .hunk(file, hunk, _): "h\(file).\(hunk)"
        case let .line(file, hunk, line, _, _, _): "l\(file).\(hunk).\(line)"
        case let .pair(file, hunk, row, _, _, _, _): "p\(file).\(hunk).\(row)"
        case let .omitted(file, _): "o\(file)"
        case let .binary(file): "b\(file)"
        case let .unchanged(file): "u\(file)"
        }
    }
}

public enum DiffRows {
    public static func rows(_ files: [VPDiffFile], layout: DiffLayout, collapsed: Set<String>) -> [DiffRow] {
        var rows: [DiffRow] = []
        for (index, file) in files.enumerated() {
            let expanded = !collapsed.contains(file.path)
            rows.append(.file(index: index, file: file, expanded: expanded))
            guard expanded else { continue }
            if file.binary {
                rows.append(.binary(file: index))
            } else if file.bodyOmitted {
                rows.append(.omitted(file: index, path: file.path))
            } else if file.hunks.isEmpty {
                rows.append(.unchanged(file: index))
            }
            let digits = String(file.hunks.map { max($0.oldStart + $0.oldCount, $0.newStart + $0.newCount) }.max() ?? 1).count
            for (hunkIndex, hunk) in file.hunks.enumerated() {
                rows.append(.hunk(file: index, hunk: hunkIndex, header: header(hunk)))
                switch layout {
                case .unified:
                    for (lineIndex, line) in hunk.lines.enumerated() {
                        rows.append(.line(file: index, hunk: hunkIndex, line: lineIndex, path: file.path, line, digits: digits))
                    }
                case .split:
                    for (rowIndex, pair) in split(hunk.lines).enumerated() {
                        rows.append(.pair(file: index, hunk: hunkIndex, row: rowIndex, path: file.path, left: pair.left, right: pair.right, digits: digits))
                    }
                }
            }
        }
        return rows
    }

    /// Side-by-side pairing: context shows on both sides; a run of removals
    /// followed by additions is laid out line against line.
    public static func split(_ lines: [VPDiffLine]) -> [(left: VPDiffLine?, right: VPDiffLine?)] {
        var pairs: [(left: VPDiffLine?, right: VPDiffLine?)] = []
        var removed: [VPDiffLine] = [], added: [VPDiffLine] = []
        func flush() {
            for offset in 0..<max(removed.count, added.count) {
                pairs.append((offset < removed.count ? removed[offset] : nil, offset < added.count ? added[offset] : nil))
            }
            removed = []
            added = []
        }
        for line in lines {
            switch line.kind {
            case .removed:
                if !added.isEmpty { flush() }
                removed.append(line)
            case .added:
                added.append(line)
            default:
                flush()
                pairs.append((line, line))
            }
        }
        flush()
        return pairs
    }

    public static func header(_ hunk: VPDiffHunk) -> String {
        let range = "@@ -\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@"
        return hunk.section.isEmpty ? range : "\(range) \(hunk.section)"
    }
}

/// Renders one `DiffRow`. File actions are supplied by the host app.
public struct DiffRowView: View {
    let row: DiffRow
    let toggle: (String) -> Void
    let load: (String) -> Void
    let fileMenu: (VPDiffFile) -> AnyView
    let onCommentLine: ((DiffLineTarget) -> Void)?

    public init(_ row: DiffRow, toggle: @escaping (String) -> Void, load: @escaping (String) -> Void,
                fileMenu: @escaping (VPDiffFile) -> AnyView = { _ in AnyView(EmptyView()) },
                onCommentLine: ((DiffLineTarget) -> Void)? = nil) {
        self.row = row
        self.toggle = toggle
        self.load = load
        self.fileMenu = fileMenu
        self.onCommentLine = onCommentLine
    }

    public var body: some View {
        switch row {
        case let .file(_, file, expanded):
            DiffFileHeader(file: file, expanded: expanded, toggle: { toggle(file.path) }, menu: fileMenu(file))
        case let .hunk(_, _, header):
            Text(verbatim: header)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(VeilTheme.secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(VeilTheme.link.opacity(0.08))
        case let .line(_, _, _, path, line, digits):
            UnifiedDiffLine(path: path, line: line, digits: digits, onComment: onCommentLine)
        case let .pair(_, _, _, path, left, right, digits):
            HStack(spacing: 0) {
                SplitDiffSide(path: path, line: left, side: .old, digits: digits, onComment: onCommentLine)
                Rectangle().fill(VeilTheme.separator).frame(width: 1)
                SplitDiffSide(path: path, line: right, side: .new, digits: digits, onComment: onCommentLine)
            }
        case let .omitted(_, path):
            HStack(spacing: 8) {
                Text("diff.omitted", bundle: .module).foregroundStyle(VeilTheme.secondaryText)
                Button { load(path) } label: { Text("diff.load", bundle: .module) }.buttonStyle(SecondaryCapsuleStyle())
                Spacer(minLength: 0)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        case .binary:
            note("diff.binary")
        case .unchanged:
            note("diff.unchanged")
        }
    }

    private func note(_ key: LocalizedStringKey) -> some View {
        Text(key, bundle: .module)
            .font(.system(size: 12))
            .foregroundStyle(VeilTheme.tertiaryText)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct DiffFileHeader: View {
    let file: VPDiffFile
    let expanded: Bool
    let toggle: () -> Void
    let menu: AnyView
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: toggle) {
                HStack(spacing: 7) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .foregroundStyle(VeilTheme.tertiaryText)
                        .frame(width: 10)
                    Image(systemName: DiffFileHeader.icon(file.kind)).font(.system(size: 11)).foregroundStyle(DiffFileHeader.tint(file.kind))
                    VStack(alignment: .leading, spacing: 1) {
                        pathText
                        if !file.oldPath.isEmpty {
                            Text("diff.renamed_from \(file.oldPath)", bundle: .module)
                                .font(.system(size: 11))
                                .foregroundStyle(VeilTheme.tertiaryText)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                    }
                    Spacer(minLength: 6)
                    if !file.binary { ChangeCounts(additions: Int(file.additions), deletions: Int(file.deletions)) }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text(expanded ? "diff.collapse" : "diff.expand", bundle: .module))
            menu
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(hovering ? VeilTheme.rowHover : VeilTheme.surface)
        .onHover { hovering = $0 }
    }

    /// Directory dimmed, file name emphasized.
    private var pathText: some View {
        let directory = (file.path as NSString).deletingLastPathComponent
        let name = HiddenControlVisuals.visualize((file.path as NSString).lastPathComponent)
        return (Text(verbatim: directory.isEmpty ? "" : directory + "/").foregroundColor(VeilTheme.secondaryText)
            + Text(verbatim: name).foregroundColor(VeilTheme.primaryText).fontWeight(.medium))
            .font(.system(size: 12.5))
            .lineLimit(1)
            .truncationMode(.head)
            .help(Text(verbatim: file.path))
    }

    static func icon(_ kind: VPFileChangeKind) -> String {
        switch kind {
        case .add: "plus.square"
        case .delete: "minus.square"
        case .move: "arrow.right.square"
        default: "square.and.pencil"
        }
    }

    static func tint(_ kind: VPFileChangeKind) -> Color {
        switch kind {
        case .add: VeilTheme.added
        case .delete: VeilTheme.removed
        default: VeilTheme.secondaryText
        }
    }
}

enum DiffStyle {
    static let font = Font.system(size: 12, design: .monospaced)
    static func numberWidth(_ digits: Int) -> CGFloat { CGFloat(max(digits, 2)) * 7.4 + 10 }

    static func background(_ kind: VPDiffLineKind) -> Color {
        switch kind {
        case .added: VeilTheme.added.opacity(0.13)
        case .removed: VeilTheme.removed.opacity(0.13)
        default: .clear
        }
    }

    static func marker(_ kind: VPDiffLineKind) -> String {
        switch kind {
        case .added: "+"
        case .removed: "−"
        default: " "
        }
    }

    static func number(_ value: UInt32) -> String { value == 0 ? "" : String(value) }
}

/// Old number, new number, marker and text. Long lines wrap.
struct UnifiedDiffLine: View {
    let path: String
    let line: VPDiffLine
    let digits: Int
    let onComment: ((DiffLineTarget) -> Void)?
    @State private var hovering = false

    private var target: DiffLineTarget {
        let side = line.kind == .removed ? "old" : "new"
        let number = line.kind == .removed ? line.oldNumber : (line.newNumber > 0 ? line.newNumber : line.oldNumber)
        return DiffLineTarget(path: path, side: side, lineNumber: number, text: line.text)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if let onComment {
                Button { onComment(target) } label: {
                    Image(systemName: "plus.bubble")
                        .font(.system(size: 10))
                        .foregroundStyle(VeilTheme.link)
                        .frame(width: 18, height: 16)
                        .opacity(hovering ? 1 : 0)
                }
                .buttonStyle(.plain)
                .help(Text("diff.comment_line", bundle: .module))
                .accessibilityLabel(Text("diff.comment_line", bundle: .module))
            }
            Text(verbatim: DiffStyle.number(line.oldNumber)).frame(width: DiffStyle.numberWidth(digits), alignment: .trailing)
                .foregroundStyle(VeilTheme.tertiaryText)
            Text(verbatim: DiffStyle.number(line.newNumber)).frame(width: DiffStyle.numberWidth(digits), alignment: .trailing)
                .foregroundStyle(VeilTheme.tertiaryText)
            Text(verbatim: DiffStyle.marker(line.kind)).frame(width: 18).foregroundStyle(markerTint)
            LineText(line: line)
        }
        .font(DiffStyle.font)
        .padding(.vertical, 1)
        .background(DiffStyle.background(line.kind))
        .onHover { hovering = $0 }
    }

    private var markerTint: Color {
        line.kind == .added ? VeilTheme.added : (line.kind == .removed ? VeilTheme.removed : VeilTheme.tertiaryText)
    }
}

struct SplitDiffSide: View {
    enum Side { case old, new }
    let path: String
    let line: VPDiffLine?
    let side: Side
    let digits: Int
    let onComment: ((DiffLineTarget) -> Void)?
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            if let onComment, let line {
                let number = side == .old ? line.oldNumber : line.newNumber
                Button {
                    onComment(DiffLineTarget(path: path, side: side == .old ? "old" : "new", lineNumber: number, text: line.text))
                } label: {
                    Image(systemName: "plus.bubble")
                        .font(.system(size: 10))
                        .foregroundStyle(VeilTheme.link)
                        .frame(width: 16, height: 16)
                        .opacity(hovering ? 1 : 0)
                }
                .buttonStyle(.plain)
                .help(Text("diff.comment_line", bundle: .module))
                .accessibilityLabel(Text("diff.comment_line", bundle: .module))
            }
            Text(verbatim: line.map { DiffStyle.number(side == .old ? $0.oldNumber : $0.newNumber) } ?? "")
                .frame(width: DiffStyle.numberWidth(digits), alignment: .trailing)
                .foregroundStyle(VeilTheme.tertiaryText)
                .padding(.trailing, 6)
            if let line { LineText(line: line) } else { Spacer(minLength: 0) }
        }
        .font(DiffStyle.font)
        .padding(.vertical, 1)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(line.map { $0.kind == .context ? Color.clear : DiffStyle.background($0.kind) } ?? VeilTheme.surface.opacity(0.6))
        .onHover { hovering = $0 }
    }
}

/// The text of a line, verbatim; agent-written code is never interpreted (SEC-06).
public enum HiddenControlVisuals {
    /// Directional-formatting and zero-width characters central to Trojan-Source
    /// style deception (CVE-2021-42574): invisible in rendered text, so a reviewer
    /// sees different code than the compiler does. Diff rendering swaps each one
    /// for a visible ASCII tag; everything else passes through untouched.
    static let replacements: [Character: String] = [
        "\u{202A}": "<LRE>", "\u{202B}": "<RLE>", "\u{202C}": "<PDF>",
        "\u{202D}": "<LRO>", "\u{202E}": "<RLO>",
        "\u{2066}": "<LRI>", "\u{2067}": "<RLI>", "\u{2068}": "<FSI>", "\u{2069}": "<PDI>",
        "\u{200E}": "<LRM>", "\u{200F}": "<RLM>", "\u{200B}": "<ZWSP>",
        "\u{2060}": "<WJ>", "\u{FEFF}": "<BOM>",
    ]

    public static func visualize(_ text: String) -> String {
        guard text.contains(where: { replacements[$0] != nil }) else { return text }
        var output = ""
        output.reserveCapacity(text.count)
        for character in text {
            if let replacement = replacements[character] {
                output.append(replacement)
            } else {
                output.append(character)
            }
        }
        return output
    }
}

struct LineText: View {
    let line: VPDiffLine

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: line.text.isEmpty ? " " : HiddenControlVisuals.visualize(line.text))
                .foregroundStyle(VeilTheme.primaryText)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if line.noNewline {
                Image(systemName: "nosign")
                    .font(.system(size: 9))
                    .foregroundStyle(VeilTheme.tertiaryText)
                    .help(Text("diff.no_newline", bundle: .module))
                    .accessibilityLabel(Text("diff.no_newline", bundle: .module))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.trailing, 8)
    }
}
