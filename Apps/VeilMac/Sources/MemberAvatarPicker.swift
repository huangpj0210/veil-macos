import AppKit
import SwiftUI
import VeilProtocol
import VeilUI

extension VPTeamMember {
    var author: MessageAuthor { MessageAuthor(name: name, glyph: avatar, color: color) }
}

enum MemberLook {
    static let colors = [
        "#5496E5", "#E9B43B", "#59BBA4", "#8569ED", "#DF5946",
        "#EA923C", "#D3629C", "#101015", "#278893", "#A76A4A"
    ]

    static func fresh(among members: [VPTeamMember]) -> (glyph: String, color: String) {
        let used = Set(members.map { MemberAvatarStyle(token: $0.avatar).form })
        let usedColors = Set(members.map(\.color))
        let forms = MemberAvatarStyle.Form.allCases
        let form = forms.first { !used.contains($0) } ?? forms[members.count % forms.count]
        let color = colors.first { !usedColors.contains($0) } ?? colors[members.count % colors.count]
        return (MemberAvatarStyle(form: form).token, color)
    }
}

/// All controls edit the sheet's draft. The preview is the same view the chat uses.
struct MemberAvatarPicker: View {
    @Binding var glyph: String
    @Binding var color: String

    private var style: MemberAvatarStyle { MemberAvatarStyle(token: glyph) }
    private var tint: Binding<Color> {
        Binding(get: { MessageAuthor(name: "", color: color).tintColor ?? VeilTheme.chatAccent }, set: { value in
            guard let rgb = NSColor(value).usingColorSpace(.sRGB) else { return }
            let bytes = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map { Int(($0 * 255).rounded()) }
            color = String(format: "#%02X%02X%02X", bytes[0], bytes[1], bytes[2])
        })
    }

    var body: some View {
        HStack(spacing: 18) {
            VStack(spacing: 10) {
                MemberAvatarView(MessageAuthor(name: "", glyph: glyph, color: color), size: 74)
                Button(action: shuffle) {
                    Label("team.editor.shuffle", systemImage: "shuffle").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help(Text("team.editor.shuffle"))
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                GridRow {
                    Text("team.editor.avatar")
                        .padding(.top, 10)
                        .gridCellAnchor(.topLeading)
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(36), spacing: 5), count: 10),
                              alignment: .leading, spacing: 4) {
                        ForEach(MemberAvatarStyle.Form.allCases, id: \.self) { form in
                            choice(.init(form: form, eyes: style.eyes, animated: style.animated),
                                   selected: form == style.form, label: form.label)
                                .accessibilityIdentifier("team.editor.avatar.\(form.rawValue)")
                        }
                    }
                }
                GridRow {
                    Text("team.editor.eyes")
                    HStack(spacing: 5) {
                        ForEach(MemberAvatarStyle.Eyes.allCases, id: \.self) { eyes in
                            choice(.init(form: style.form, eyes: eyes, animated: style.animated),
                                   selected: eyes == style.eyes, label: eyes.label)
                        }
                    }
                }
                GridRow {
                    Text("team.editor.color")
                    HStack(spacing: 3) {
                        ForEach(MemberLook.colors, id: \.self) { candidate in
                            Button { color = candidate } label: {
                                Circle()
                                    .fill(MessageAuthor(name: "", color: candidate).tintColor ?? VeilTheme.chatAccent)
                                    .frame(width: 19, height: 19)
                                    .frame(width: 26, height: 26)
                                    .overlay {
                                        if color == candidate { Circle().strokeBorder(VeilTheme.primaryText, lineWidth: 1.5) }
                                    }
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text("team.editor.color"))
                            .accessibilityValue(Text(verbatim: candidate))
                            .accessibilityAddTraits(color == candidate ? .isSelected : [])
                        }
                        ColorPicker("team.editor.color", selection: tint, supportsOpacity: false)
                            .labelsHidden()
                        Spacer(minLength: 4)
                        Toggle("team.editor.animate", isOn: Binding(get: { style.animated }, set: { animate in
                            var changed = style
                            changed.animated = animate
                            glyph = changed.token
                        }))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .fixedSize()
                        .accessibilityIdentifier("team.editor.animate")
                    }
                }
            }
            .font(.system(size: 12))
        }
        .padding(.vertical, 6)
    }

    private func choice(_ candidate: MemberAvatarStyle, selected: Bool, label: LocalizedStringKey) -> some View {
        Button { glyph = candidate.token } label: {
            MemberAvatarView(MessageAuthor(name: "", glyph: candidate.token, color: color), size: 25, animate: false)
                .frame(width: 36, height: 36)
                .background(selected ? VeilTheme.chatSelected : .clear, in: RoundedRectangle(cornerRadius: 10))
                .overlay {
                    if selected { RoundedRectangle(cornerRadius: 10).strokeBorder(VeilTheme.chatAccent, lineWidth: 1.5) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
        .help(Text(label))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func shuffle() {
        let forms = MemberAvatarStyle.Form.allCases.filter { $0 != style.form }
        glyph = MemberAvatarStyle(form: forms.randomElement() ?? .cat,
                                  eyes: MemberAvatarStyle.Eyes.allCases.randomElement() ?? .glance,
                                  animated: style.animated).token
        color = MemberLook.colors.filter { $0 != color }.randomElement() ?? MemberLook.colors[0]
    }
}

private extension MemberAvatarStyle.Form {
    var label: LocalizedStringKey {
        switch self {
        case .bean: "team.avatar.bean"
        case .cat: "team.avatar.cat"
        case .cloud: "team.avatar.cloud"
        case .drop: "team.avatar.drop"
        case .bunny: "team.avatar.bunny"
        case .blob: "team.avatar.blob"
        case .tile: "team.avatar.tile"
        case .peak: "team.avatar.peak"
        case .star: "team.avatar.star"
        case .ghost: "team.avatar.ghost"
        case .bear: "team.avatar.bear"
        case .sprout: "team.avatar.sprout"
        case .heart: "team.avatar.heart"
        case .flame: "team.avatar.flame"
        case .fish: "team.avatar.fish"
        case .flower: "team.avatar.flower"
        case .mushroom: "team.avatar.mushroom"
        case .planet: "team.avatar.planet"
        case .bat: "team.avatar.bat"
        case .crown: "team.avatar.crown"
        }
    }
}

private extension MemberAvatarStyle.Eyes {
    var label: LocalizedStringKey {
        switch self {
        case .glance: "team.avatar.glance"
        case .round: "team.avatar.round"
        case .grin: "team.avatar.grin"
        case .focus: "team.avatar.focus"
        case .wink: "team.avatar.wink"
        case .sleepy: "team.avatar.sleepy"
        case .calm: "team.avatar.calm"
        case .squeeze: "team.avatar.squeeze"
        case .sparkle: "team.avatar.sparkle"
        case .love: "team.avatar.love"
        }
    }
}
