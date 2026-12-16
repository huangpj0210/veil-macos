import SwiftUI

/// The 36 pt rail buttons use a 20 pt drawing area. Each symbol's point
/// size compensates for its aspect ratio and alignment insets.
enum RailIcon {
    case home, threads, chats, members, board, scheduled, agents, usage, library(AgentLibrarySection), settings

    @MainActor func view(selected: Bool = false) -> some View {
        artwork(selected: selected)
            .symbolVariant(selected ? .fill : .none)
            .frame(width: 20, height: 20)
    }

    @MainActor @ViewBuilder private func artwork(selected: Bool) -> some View {
        switch self {
        case .home:
            Image(systemName: NavigationSymbol.home).font(.system(size: 17)).offset(y: -0.5)
        case .threads:
            Image(systemName: NavigationSymbol.threads).font(.system(size: 17.5))
        case .chats:
            Image(systemName: NavigationSymbol.chats).font(.system(size: 14, weight: .medium)).offset(y: 0.5)
        case .members: RailDrawing.members.view(selected)
        case .board: RailDrawing.board.view(selected)
        case .scheduled:
            Image(systemName: NavigationSymbol.scheduled).font(.system(size: 18))
        case .agents: RailDrawing.robot.view(selected)
        case .usage: RailDrawing.usage.view(selected)
        case .library(.skills):
            AgentLibrarySection.skills.icon.font(.system(size: 17)).offset(x: 0.5)
        case .library(.mcp): RailDrawing.mcp.view(selected)
        case .settings:
            Image(systemName: NavigationSymbol.settings).font(.system(size: 17.5))
        }
    }
}

/// Compact variants of wide or dense marks. Build the paths once and keep
/// their outer edges fixed when switching between outline and fill.
private struct RailDrawing {
    let outline: Path
    let filled: Path

    func view(_ selected: Bool) -> some View {
        (selected ? filled : outline).fill(style: FillStyle(eoFill: true))
    }

    static let board = tiles([
        CGRect(x: 1, y: 2, width: 8.5, height: 7),
        CGRect(x: 1, y: 11, width: 8.5, height: 7),
        CGRect(x: 11.5, y: 2, width: 7.5, height: 16),
    ], radius: 2, stroke: 1.35)

    static let usage = tiles([
        CGRect(x: 0.5, y: 9, width: 5, height: 9),
        CGRect(x: 7, y: 5.5, width: 5, height: 12.5),
        CGRect(x: 13.5, y: 1, width: 5, height: 17),
    ], radius: 1.8, stroke: 1.3)

    private static func tiles(_ rects: [CGRect], radius: CGFloat, stroke: CGFloat) -> Self {
        var filled = Path()
        var outline = Path()
        for rect in rects {
            let tile = Path(roundedRect: rect, cornerRadius: radius)
            filled.addPath(tile)
            outline.addPath(tile)
            outline.addPath(Path(roundedRect: rect.insetBy(dx: stroke, dy: stroke), cornerRadius: radius - stroke))
        }
        return Self(outline: outline, filled: filled)
    }

    static let members: Self = {
        var people = Path()
        people.addEllipse(in: CGRect(x: 10.25, y: 2.25, width: 5.5, height: 5.5))
        people.addEllipse(in: CGRect(x: 2.75, y: 4, width: 4.5, height: 4.5))
        people.move(to: CGPoint(x: 8.5, y: 17.25))
        people.addQuadCurve(to: CGPoint(x: 7, y: 15.75), control: CGPoint(x: 6.75, y: 17.25))
        people.addCurve(to: CGPoint(x: 19, y: 15.75), control1: CGPoint(x: 8, y: 9.25), control2: CGPoint(x: 18, y: 9.25))
        people.addQuadCurve(to: CGPoint(x: 17.5, y: 17.25), control: CGPoint(x: 19.25, y: 17.25))
        people.closeSubpath()

        // Leave a gap between the back shoulder and the front silhouette.
        people.move(to: CGPoint(x: 4, y: 17.25))
        people.addLine(to: CGPoint(x: 2.5, y: 17.25))
        people.addQuadCurve(to: CGPoint(x: 1, y: 15.75), control: CGPoint(x: 0.75, y: 17.25))
        people.addQuadCurve(to: CGPoint(x: 6, y: 12), control: CGPoint(x: 1.75, y: 11.5))
        let outline = people.strokedPath(StrokeStyle(lineWidth: 1.45, lineCap: .round, lineJoin: .round))
        people.addQuadCurve(to: CGPoint(x: 4.5, y: 17.25), control: CGPoint(x: 4, y: 14.5))
        people.closeSubpath()
        return Self(outline: outline, filled: people.union(outline))
    }()

    static let robot: Self = {
        var face = Path(roundedRect: CGRect(x: 2, y: 4.5, width: 16, height: 13.5), cornerRadius: 3.8)
        face.addEllipse(in: CGRect(x: 8.5, y: 0, width: 3, height: 3))
        face.addRect(CGRect(x: 9.25, y: 3, width: 1.5, height: 1.5))
        for x in [0.0, 18.0] {
            face.addPath(Path(roundedRect: CGRect(x: x, y: 9, width: 2, height: 4.5), cornerRadius: 0.75))
        }
        for x in [5.75, 11.75] {
            face.addEllipse(in: CGRect(x: x, y: 9, width: 2.5, height: 2.5))
        }
        face.addPath(Path(roundedRect: CGRect(x: 7.5, y: 13, width: 5, height: 1.4), cornerRadius: 0.7))
        var outline = face
        outline.addPath(Path(roundedRect: CGRect(x: 3.5, y: 6, width: 13, height: 10.5), cornerRadius: 2.4))
        return Self(outline: outline, filled: face)
    }()

    static let mcp: Self = {
        let centers = [CGPoint(x: 10, y: 3.25), CGPoint(x: 3, y: 15.25), CGPoint(x: 17, y: 15.25)]
        var links = Path()
        links.addLines(centers)
        links.closeSubpath()
        var nodes = Path()
        var holes = Path()
        for center in centers {
            let node = CGRect(x: center.x - 3, y: center.y - 3, width: 6, height: 6)
            nodes.addEllipse(in: node)
            holes.addEllipse(in: node.insetBy(dx: 1.5, dy: 1.5))
        }
        var outline = links.strokedPath(StrokeStyle(lineWidth: 1.6)).union(nodes)
        outline.addPath(holes)
        let filled = links.strokedPath(StrokeStyle(lineWidth: 2.6)).union(nodes)
        return Self(outline: outline, filled: filled)
    }()
}
