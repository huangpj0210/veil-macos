import SwiftUI
import VeilClientRuntime
import VeilProtocol
import VeilUI

extension ThreadPageContent {
    /// Chat places the jump action in the composer, clear of selectable text and table controls.
    var usesChatJump: Bool {
        guard chat != nil, let thread, thread.pipelineTemplate.isEmpty else { return false }
        return host.shell.threads[thread.parentThreadID]?.pipelineTemplate.isEmpty ?? true
    }

    func bottomOverlays(proxy: ScrollViewProxy, reduceMotion: Bool) -> some View {
        func scrollToBottom() {
            viewport.perform(viewport.requestScrollToBottom(animated: !reduceMotion), proxy: proxy, reduceMotion: reduceMotion)
        }
        return ZStack {
            chatWaitingHint(scrollToBottom: scrollToBottom)
                .padding(.horizontal, chat == nil ? 0 : 58)
            if showsScrollToBottom && !usesChatJump {
                Button {
                    showsScrollToBottom = false
                    scrollToBottom()
                } label: {
                    Image(systemName: "arrow.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(VeilTheme.primaryText)
                        .frame(width: chat == nil ? 30 : 32, height: chat == nil ? 30 : 32)
                        .background(VeilTheme.surfaceRaised, in: Circle())
                        .overlay(Circle().strokeBorder(VeilTheme.border))
                        .shadow(color: .black.opacity(0.14), radius: 6, y: 2)
                }
                .buttonStyle(.plain)
                .help(Text("conversation.scroll_to_bottom"))
                .accessibilityLabel(Text("conversation.scroll_to_bottom"))
                .frame(maxWidth: chat == nil ? nil : ChatLayout.column, alignment: .trailing)
                .padding(.horizontal, chat == nil ? 0 : ChatLayout.inset)
                .transition(.opacity.combined(with: .scale(scale: 0.9)))
            }
        }
        .padding(.bottom, dockHeight + 12)
    }
}
