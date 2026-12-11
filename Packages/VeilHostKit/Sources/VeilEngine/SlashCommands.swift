import Foundation

/// A native slash command or built-in skill advertised by an agent instance.
public struct SlashCommandInfo: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case command
        case skill
    }

    public var name: String
    public var description: String?
    public var inputHint: String?
    public var kind: Kind

    public init(name: String, description: String? = nil, inputHint: String? = nil, kind: Kind = .command) {
        self.name = name
        self.description = description
        self.inputHint = inputHint
        self.kind = kind
    }
}
