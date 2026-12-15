import SwiftUI

/// THR-02. When a turn finishes, many activity rows can disappear at the same
/// time as the final Markdown reply changes height. A lazy stack can then
/// underestimate the entire document, leaving no way to scroll to the reply.
/// Measure a bounded window of recent visible rows across turn boundaries.
/// Keep older turns and long runs of expanded activity virtualized.
public struct TimelineRowStack<Content: View>: View {
    private let history: ArraySlice<TimelinePresentation.Row>
    private let tail: ArraySlice<TimelinePresentation.Row>
    private let spacing: CGFloat
    private let content: (TimelinePresentation.Row) -> Content

    public init(
        _ timeline: TimelinePresentation,
        expandedTurns: Set<String>,
        spacing: CGFloat,
        @ViewBuilder content: @escaping (TimelinePresentation.Row) -> Content
    ) {
        // Remove folded rows before virtualization. A lazy ForEach whose items
        // emit zero or several siblings can retain blank space after a fold.
        let rows = timeline.rows.filter { row in
            timeline.turnFoldsByAnchor[row.id] != nil || row.id == timeline.workingAnchorRowID
                || !timeline.isRowHidden(row.id, expandedTurns: expandedTurns)
        }
        // Keep at least a screen of recent messages mounted when the document
        // shrinks. Move the boundary in batches, not on every streaming insert.
        let batch = 16
        let split = max(0, rows.count / batch - 1) * batch
        history = rows[..<split]
        tail = rows[split...]
        self.spacing = spacing
        self.content = content
    }

    public var body: some View {
        if !history.isEmpty {
            LazyVStack(alignment: .leading, spacing: spacing) {
                ForEach(history) { row in
                    // A date separator, working header and message form one
                    // stable layout child, even as the turn changes state.
                    VStack(alignment: .leading, spacing: spacing) { content(row) }
                }
            }
        }
        ForEach(tail, content: content)
    }
}
