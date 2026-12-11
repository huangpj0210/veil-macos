import SwiftUI
import VeilUI

/// A top bar aligned with the traffic lights. When the thread/project sidebar
/// is hidden (collapsed or on global pages), it makes room for the traffic
/// lights and offers navigation controls and, on home routes, the sidebar toggle.
struct TopBar<Leading: View, Trailing: View>: View {
    @Environment(WindowModel.self) private var window
    @Environment(\.windowChrome) private var chrome
    @Environment(\.isSecondarySplitPane) private var isSecondarySplitPane
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewBuilder let leading: Leading
    @ViewBuilder let trailing: Trailing

    private var showsWindowChromeControls: Bool { !isSecondarySplitPane && !window.showsSidebarList }
    private var leadingPadding: CGFloat {
        showsWindowChromeControls ? max(16, chrome.leadingInset - VeilTheme.Metrics.railWidth) : 16
    }

    var body: some View {
        HStack(spacing: 6) {
            if showsWindowChromeControls {
                HStack(spacing: 2) {
                    if window.route.isConversation {
                        ChromeButton("sidebar.left", help: "sidebar.toggle") {
                            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { window.sidebarVisible = true }
                        }
                    }
                    ChromeButton("chevron.left", help: "nav.back") { window.goBack() }.disabled(!window.canGoBack)
                    ChromeButton("chevron.right", help: "nav.forward") { window.goForward() }.disabled(!window.canGoForward)
                }
                .padding(.trailing, 4)
            }
            leading
                .lineLimit(1)
            Spacer(minLength: 12)
            trailing
        }
        .padding(.leading, leadingPadding)
        .padding(.trailing, 16)
        .frame(height: chrome.barHeight)
        .background(WindowDragArea())
    }
}
