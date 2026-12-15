import SwiftUI
import AppKit

extension Image {
    /// Veil's symbol for agents in general: a robot head, drawn as a custom
    /// symbol so it sizes and weighs like the system symbols beside it.
    public static var agent: Image { Image("robot", bundle: .module) }
}

/// An agent's own mark, looked up by driver code (`agent.<driver>` in the
/// asset catalog); agents without one get the robot symbol. The marks are the
/// vendors' (from lobe-icons, see `Scripts/gen-agent-icons.py`): requirements
/// §7.3 C6 asks for written permission before a release shows them.
public struct AgentLogo: View {
    public static let neutralIconsKey = "appearance.neutralAgentIcons"
    public static let defaultNeutralIcons: Bool = {
        #if VEIL_NEUTRAL_ICONS
        return true
        #else
        return false
        #endif
    }()

    @AppStorage(Self.neutralIconsKey) private var neutralIcons = Self.defaultNeutralIcons
    let driver: String
    let size: CGFloat

    public init(_ driver: String, size: CGFloat) {
        self.driver = driver
        self.size = size
    }

    public var body: some View {
        if !neutralIcons && !Self.defaultNeutralIcons && Self.hasMark(driver) {
            Image("agent.\(driver)", bundle: .module)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else {
            Image.agent
                .font(.system(size: size * 0.8))
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }

    @MainActor private static var marks: [String: Bool] = [:]

    @MainActor static func hasMark(_ driver: String) -> Bool {
        if let known = marks[driver] { return known }
        let found = Bundle.module.image(forResource: "agent.\(driver)") != nil
        marks[driver] = found
        return found
    }
}

/// The mark on a rounded tile, as agent cards show it.
public struct AgentTile: View {
    let driver: String
    let size: CGFloat

    public init(_ driver: String, size: CGFloat = 40) {
        self.driver = driver
        self.size = size
    }

    public var body: some View {
        AgentLogo(driver, size: size * 0.56)
            .foregroundStyle(VeilTheme.primaryText)
            .frame(width: size, height: size)
            .background(VeilTheme.rowSelected, in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
    }
}
