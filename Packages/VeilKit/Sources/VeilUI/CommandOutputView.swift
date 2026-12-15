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

/// Parse every byte in order off the UI actor. Only complete display
/// snapshots may be dropped, never split UTF-8, terminal controls or resets.
actor CommandOutputRenderer {
    struct Frame: Sendable, Equatable {
        var text: String
        var truncated: Bool
        var done: Bool
    }

    private var screen = TerminalScreen(maxLines: 4000)
    private var scheduled: Task<Void, Never>?
    private var dirty = false
    private var truncated = false
    private var done = false
    private let output: AsyncStream<Frame>.Continuation

    private init(_ output: AsyncStream<Frame>.Continuation) { self.output = output }

    nonisolated static func frames(_ input: AsyncStream<CommandOutputChunk>) -> AsyncStream<Frame> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let worker = Task.detached(priority: .userInitiated) {
                let renderer = CommandOutputRenderer(continuation)
                for await chunk in input {
                    guard !Task.isCancelled else { break }
                    await renderer.consume(chunk)
                    if chunk.done { break }
                }
                await renderer.finish()
            }
            continuation.onTermination = { _ in worker.cancel() }
        }
    }

    private func consume(_ chunk: CommandOutputChunk) {
        if chunk.reset { screen.reset() }
        screen.feed(chunk.data)
        dirty = true
        truncated = chunk.truncated
        done = chunk.done
        guard scheduled == nil, !done else { return }
        scheduled = Task {
            do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
            publish()
        }
    }

    private func publish() {
        scheduled = nil
        guard dirty, !Task.isCancelled else { return }
        dirty = false
        output.yield(Frame(text: screen.renderedText(), truncated: truncated, done: done))
    }

    private func finish() {
        scheduled?.cancel()
        publish()
        output.finish()
    }
}

/// Bounded live terminal view for an expanded command row in the timeline (THR-02).
/// Subscribes only while expanded; collapsing cancels the underlying VP stream.
struct CommandOutputView: View {
    let item: VPItem
    var subscribe: ((String) -> AsyncStream<CommandOutputChunk>)? = nil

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
            receivedAny = false
            failed = false
            truncated = false
            done = false
            for await frame in CommandOutputRenderer.frames(subscribe(item.id)) {
                guard !Task.isCancelled else { return }
                outputText = frame.text
                truncated = frame.truncated
                done = frame.done
                receivedAny = true
            }
            guard !Task.isCancelled else { return }
            if !done { failed = true }
            done = true
        }
    }
}
