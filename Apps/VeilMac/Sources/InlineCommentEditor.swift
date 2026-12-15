import SwiftUI
import VeilClientRuntime
import VeilUI

struct InlineCommentEditor: View {
    let target: DiffLineTarget
    @Binding var reviewComments: [ReviewComment]
    let close: () -> Void
    @State private var commentText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: target.lineNumber > 0 ? "\(target.path):\(target.lineNumber)" : target.path)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.head)
            if !target.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(verbatim: target.text)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(2)
                    .padding(6)
                    .frame(maxWidth: 300, alignment: .leading)
                    .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 6))
            }
            TextField("review.comment.placeholder", text: $commentText, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...5)
                .frame(width: 300)
            HStack {
                Spacer()
                Button("action.cancel") { close() }
                    .buttonStyle(SecondaryCapsuleStyle())
                Button("review.comment.add") {
                    let trimmed = commentText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    reviewComments.append(ReviewComment(path: target.path, lineNumber: target.lineNumber, side: target.side,
                                                        snippet: target.text, body: trimmed))
                    close()
                    commentText = ""
                }
                .buttonStyle(.borderedProminent)
                .disabled(commentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
    }
}
