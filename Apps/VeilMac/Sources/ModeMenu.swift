import SwiftUI
import VeilProtocol
import VeilUI

struct ModeMenu: View {
    let modes: [VPRuntimeMode]
    let mode: VPRuntimeMode
    var support: [VPRuntimeModeSupport] = []
    /// A bordered button with the menu indicator, as in the model picker's footer.
    var bordered = false
    let change: (VPRuntimeMode) -> Void
    @State private var showingModes = false

    private var labelColor: Color {
        if mode == .fullAccess { return VeilTheme.warning }
        return bordered ? VeilTheme.secondaryText : VeilTheme.composerSecondaryText
    }

    var body: some View {
        let button = Button { showingModes.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: Self.icon(mode)).font(.system(size: 11))
                Text(verbatim: VeilLabels.mode(mode)).font(.system(size: 12.5))
                if bordered { Image(systemName: "chevron.up.chevron.down").font(.system(size: 9)) }
            }
            .foregroundStyle(labelColor)
            .contentShape(Rectangle())
        }
        Group {
            if bordered {
                button.buttonStyle(.bordered)
            } else {
                button.buttonStyle(.plain)
            }
        }
        .fixedSize()
        .help(Text("composer.mode"))
        .popover(isPresented: $showingModes, arrowEdge: .top) {
            modeChoices
        }
    }

    private var modeChoices: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("composer.mode")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(VeilTheme.secondaryText)
                .padding(.horizontal, 8)
                .padding(.bottom, 4)
            ForEach(modes, id: \.self) { item in
                Button {
                    showingModes = false
                    if item != mode { change(item) }
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: Self.icon(item))
                            .frame(width: 16)
                            .foregroundStyle(item == .fullAccess ? VeilTheme.warning :
                                (item == mode ? VeilTheme.accent : VeilTheme.secondaryText))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: VeilLabels.mode(item))
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(VeilTheme.primaryText)
                            if let detail = support.row(for: item)?.permissionSummary ?? support.nativeModeLabel(for: item),
                               detail != VeilLabels.mode(item) {
                                Text(verbatim: detail)
                                    .multilineTextAlignment(.leading)
                                    .font(.system(size: 12))
                                    .foregroundStyle(VeilTheme.secondaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 4)
                        if item == mode {
                            Image(systemName: "checkmark")
                                .foregroundStyle(VeilTheme.accent)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(item == mode ? VeilTheme.rowSelected : Color.clear,
                                in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Text(verbatim: support.row(for: item)?.nativeID ?? VeilLabels.mode(item)))
                .accessibilityAddTraits(item == mode ? .isSelected : [])
            }
            if modes.contains(.supervised), support.row(for: .supervised)?.isReadOnly != true {
                Divider().padding(.vertical, 4)
                Label("composer.mode.supervised.notice", systemImage: "info.circle")
                    .font(.system(size: 11.5))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 4)
            }
        }
        .padding(10)
        .frame(width: 350)
        .background(VeilTheme.surface)
    }

    static func icon(_ mode: VPRuntimeMode) -> String {
        switch mode {
        case .autoAcceptEdits: "pencil.and.outline"
        case .auto: "wand.and.stars"
        case .fullAccess: "exclamationmark.shield"
        default: "hand.raised"
        }
    }
}


private extension VPRuntimeModeSupport {
    var isReadOnly: Bool {
        nativeID.hasPrefix("approvalPolicy=") && nativeID.hasSuffix("sandbox=read-only")
    }

    // Codex declares a combination of settings instead of a named mode.
    var permissionSummary: String? {
        guard nativeID.hasPrefix("approvalPolicy=") else { return nil }
        switch mode {
        case .supervised where isReadOnly: return String(localized: "composer.mode.readOnly")
        case .autoAcceptEdits: return String(localized: "composer.mode.workspace")
        case .auto: return String(localized: "composer.mode.review")
        case .fullAccess: return String(localized: "composer.mode.unrestricted")
        default: return nil
        }
    }
}

extension Array where Element == VPRuntimeModeSupport {
    func row(for mode: VPRuntimeMode) -> VPRuntimeModeSupport? {
        first { $0.mode == mode }
    }

    func nativeModeLabel(for mode: VPRuntimeMode) -> String? {
        guard let row = row(for: mode) else { return nil }
        let name = row.nativeName.isEmpty ? row.nativeID : row.nativeName
        return name.isEmpty ? nil : name
    }

    func fallbackMode(for mode: VPRuntimeMode) -> VPRuntimeMode? {
        guard let fallback = row(for: mode)?.fallback, fallback != .unspecified else { return nil }
        return fallback
    }
}
