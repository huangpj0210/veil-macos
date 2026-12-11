import SwiftUI
import VeilClientRuntime
import VeilProtocol

/// One chunk or snapshot from `item.output.subscribe` (THR-02, §6.4).
public struct CommandOutputChunk: Sendable, Equatable {
    public var data: Data
    public var reset: Bool
    public var done: Bool
    public var truncated: Bool

    public init(data: Data, reset: Bool = false, done: Bool = false, truncated: Bool = false) {
        self.data = data
        self.reset = reset
        self.done = done
        self.truncated = truncated
    }
}

/// Bounded live terminal view for an expanded command row in the timeline (THR-02).
/// Subscribes only while expanded; collapsing cancels the underlying VP stream.
struct CommandOutputView: View {
    let item: VPItem
    var subscribe: ((String) -> AsyncStream<CommandOutputChunk>)? = nil

    @State private var screen = TerminalScreen(maxLines: 4000)
    @State private var outputText = ""
    @State private var done = false
    @State private var truncated = false
    @State private var receivedAny = false
    @State private var failed = false

    private var displayedText: String {
        if receivedAny {
            return outputText
        }
        return item.command.outputSummary
    }

    private var hasText: Bool {
        displayedText.contains { !$0.isWhitespace }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if truncated {
                Text("command.output.truncated", bundle: .module)
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
            if !receivedAny && item.status == .inProgress && subscribe != nil && !failed {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("command.output.waiting", bundle: .module)
                        .font(.system(size: 11.5))
                        .foregroundStyle(VeilTheme.secondaryText)
                }
                .padding(.vertical, 2)
            }
            if hasText {
                AutoFollowingScrollView(isLive: !done && item.status == .inProgress) {
                    Text(verbatim: displayedText)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(VeilTheme.secondaryText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 280)
            } else if done || item.status != .inProgress || failed {
                Text("command.output.empty", bundle: .module)
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.tertiaryText)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(VeilTheme.codeBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .task(id: item.id) {
            guard let subscribe else {
                done = item.status != .inProgress
                return
            }
            var sawChunk = false
            for await update in subscribe(item.id) {
                sawChunk = true
                if update.reset { screen.reset() }
                if !update.data.isEmpty { screen.feed(update.data) }
                if update.reset || !update.data.isEmpty { outputText = screen.text }
                truncated = update.truncated
                done = update.done
                receivedAny = true
            }
            if !sawChunk && item.status != .inProgress {
                done = true
                failed = item.command.outputSummary.isEmpty && item.command.outputBytes == 0
            } else if !done && item.status != .inProgress {
                done = true
            }
        }
    }
}
