import Foundation

/// MA-50. The editor and the host agree on what can be addressed by @name.
extension VPTeamMember {
    public static let maxNameLength = 32
    public static let maxDutyLength = 200
    public static let maxHandbookBytes = 16 * 1024
    public static let maxFallbacks = 8

    public static func cleanName(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    public static func nameKey(_ name: String) -> String {
        cleanName(name).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}
