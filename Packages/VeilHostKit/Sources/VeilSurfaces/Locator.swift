import Foundation

/// How an action names its target (§6.2.6). A prefix is always required, so a
/// sentence is never mistaken for a selector.
public indirect enum Locator: Sendable, Equatable, CustomStringConvertible {
    case ref(Int)
    case role(String, name: String?, exact: Bool)
    case text(String, exact: Bool)
    case label(String, exact: Bool)
    case placeholder(String, exact: Bool)
    case testID(String)
    case css(String)
    case frame(String, Locator)
    case filtered(Locator, hasText: String?, exactText: Bool, visible: Bool?)
    case first(Locator)
    case last(Locator)
    case nth(Locator, Int)

    public static let syntax = #"@12 | role=button[name="Save"] | role=button[name~="Sav"] | text="Saved" | text=saved | label="Email" | placeholder="Search" | testid=submit | css=form button.primary | frame=selector >> target, optionally followed by >> visible, >> hasText="...", >> first, >> last, or >> nth=1"#

    public static func parse(_ raw: String) throws -> Locator {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LocatorFailure.invalidSyntax(raw) }
        let segments = splitChain(trimmed)
        guard !segments.isEmpty else { throw LocatorFailure.invalidSyntax(raw) }

        var index = 0
        var frameSelector: String?
        if segments[0].hasPrefix("frame=") {
            let sel = String(segments[0].dropFirst(6)).trimmingCharacters(in: .whitespaces)
            guard !sel.isEmpty, segments.count >= 2 else { throw LocatorFailure.invalidSyntax(raw) }
            frameSelector = sel
            index = 1
        }

        var current = try parseBase(segments[index], raw: raw)
        index += 1

        while index < segments.count {
            let mod = segments[index]
            if mod == "visible" {
                current = .filtered(current, hasText: nil, exactText: false, visible: true)
            } else if mod == "first" {
                current = .first(current)
            } else if mod == "last" {
                current = .last(current)
            } else if mod.hasPrefix("nth=") {
                guard let n = Int(mod.dropFirst(4).trimmingCharacters(in: .whitespaces)), n >= 0 else {
                    throw LocatorFailure.invalidSyntax(raw)
                }
                current = .nth(current, n)
            } else if mod.hasPrefix("hasText=") {
                let body = String(mod.dropFirst(8)).trimmingCharacters(in: .whitespaces)
                guard !body.isEmpty else { throw LocatorFailure.invalidSyntax(raw) }
                let (text, exact) = parseTextBody(body)
                current = .filtered(current, hasText: text, exactText: exact, visible: nil)
            } else {
                throw LocatorFailure.invalidSyntax(raw)
            }
            index += 1
        }

        if let frameSelector {
            return .frame(frameSelector, current)
        }
        return current
    }

    private static func splitChain(_ raw: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var inQuote = false
        var escaped = false
        var i = raw.startIndex
        while i < raw.endIndex {
            let ch = raw[i]
            if escaped {
                current.append(ch)
                escaped = false
                i = raw.index(after: i)
                continue
            }
            if ch == "\\" && inQuote {
                current.append(ch)
                escaped = true
                i = raw.index(after: i)
                continue
            }
            if ch == "\"" {
                inQuote.toggle()
                current.append(ch)
                i = raw.index(after: i)
                continue
            }
            if !inQuote, raw[i...].hasPrefix(">>") {
                let seg = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !seg.isEmpty { parts.append(seg) }
                current = ""
                i = raw.index(i, offsetBy: 2)
                continue
            }
            current.append(ch)
            i = raw.index(after: i)
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { parts.append(tail) }
        return parts
    }

    private static func parseTextBody(_ body: String) -> (String, Bool) {
        if body.count >= 2, body.hasPrefix("\""), body.hasSuffix("\"") {
            return (unescapeQuoted(body.dropFirst().dropLast()), true)
        }
        return (body, false)
    }

    private static func parseBase(_ text: String, raw: String) throws -> Locator {
        if text.hasPrefix("@"), let ref = Int(text.dropFirst()), ref > 0 {
            return .ref(ref)
        } else if text.hasPrefix("ref="), let ref = Int(text.dropFirst(4)), ref > 0 {
            return .ref(ref)
        } else if text.hasPrefix("role=") {
            let body = text.dropFirst(5)
            guard let bracket = body.firstIndex(of: "[") else {
                guard !body.isEmpty, body.allSatisfy({ $0.isLetter || $0 == "-" }) else { throw LocatorFailure.invalidSyntax(raw) }
                return .role(String(body), name: nil, exact: true)
            }
            let role = String(body[..<bracket])
            var inner = body[body.index(after: bracket)...]
            guard inner.hasSuffix("]"), !role.isEmpty else { throw LocatorFailure.invalidSyntax(raw) }
            inner = inner.dropLast()
            let exact: Bool
            if inner.hasPrefix("name=") { exact = true; inner = inner.dropFirst(5) } else if inner.hasPrefix("name~=") { exact = false; inner = inner.dropFirst(6) } else {
                throw LocatorFailure.invalidSyntax(raw)
            }
            guard inner.count >= 2, inner.hasPrefix("\""), inner.hasSuffix("\"") else { throw LocatorFailure.invalidSyntax(raw) }
            return .role(role, name: Self.unescapeQuoted(inner.dropFirst().dropLast()), exact: exact)
        } else if text.hasPrefix("text=") {
            let body = String(text.dropFirst(5))
            guard !body.isEmpty else { throw LocatorFailure.invalidSyntax(raw) }
            let (value, exact) = parseTextBody(body)
            return .text(value, exact: exact)
        } else if text.hasPrefix("label=") {
            let body = String(text.dropFirst(6))
            guard !body.isEmpty else { throw LocatorFailure.invalidSyntax(raw) }
            let (value, exact) = parseTextBody(body)
            return .label(value, exact: exact)
        } else if text.hasPrefix("placeholder=") {
            let body = String(text.dropFirst(12))
            guard !body.isEmpty else { throw LocatorFailure.invalidSyntax(raw) }
            let (value, exact) = parseTextBody(body)
            return .placeholder(value, exact: exact)
        } else if text.hasPrefix("testid=") {
            let body = String(text.dropFirst(7)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            guard !body.isEmpty else { throw LocatorFailure.invalidSyntax(raw) }
            return .testID(body)
        } else if text.hasPrefix("css=") {
            let body = String(text.dropFirst(4))
            guard !body.isEmpty else { throw LocatorFailure.invalidSyntax(raw) }
            return .css(body)
        } else {
            throw LocatorFailure.invalidSyntax(raw)
        }
    }

    private static func unescapeQuoted(_ raw: Substring) -> String {
        var result = ""
        result.reserveCapacity(raw.count)
        var escaped = false
        for character in raw {
            if escaped {
                result.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else {
                result.append(character)
            }
        }
        if escaped { result.append("\\") }
        return result
    }

    public var description: String {
        switch self {
        case let .ref(ref): return "@\(ref)"
        case let .role(role, name, exact): return name.map { "role=\(role)[name\(exact ? "" : "~")=\"\($0)\"]" } ?? "role=\(role)"
        case let .text(text, exact): return exact ? "text=\"\(text)\"" : "text=\(text)"
        case let .label(text, exact): return exact ? "label=\"\(text)\"" : "label=\(text)"
        case let .placeholder(text, exact): return exact ? "placeholder=\"\(text)\"" : "placeholder=\(text)"
        case let .testID(id): return "testid=\(id)"
        case let .css(selector): return "css=\(selector)"
        case let .frame(selector, inner): return "frame=\(selector) >> \(inner)"
        case let .filtered(base, hasText, exact, visible):
            var parts = [base.description]
            if visible == true { parts.append("visible") }
            if let hasText { parts.append(exact ? "hasText=\"\(hasText)\"" : "hasText=\(hasText)") }
            return parts.joined(separator: " >> ")
        case let .first(base): return "\(base) >> first"
        case let .last(base): return "\(base) >> last"
        case let .nth(base, index): return "\(base) >> nth=\(index)"
        }
    }
}

public enum LocatorFailure: Error, Sendable, Equatable {
    case invalidSyntax(String)
    case invalidSelector
}

/// A resolved target: the node and the frame it lives in.
public struct ResolvedNode: Sendable, Equatable {
    public var frame: String
    public var backendNodeID: Int
    public var key: NodeKey
}

/// Key names for `press` (§7.2.3), as DevTools expects them.
enum Keys {
    struct Definition {
        var key: String
        var code: String
        var keyCode: Int
        var text: String?
    }

    static let modifiers: [String: Int] = ["Alt": 1, "Option": 1, "Control": 2, "Ctrl": 2, "Meta": 4, "Command": 4, "Cmd": 4, "Shift": 8]

    static let named: [String: Definition] = {
        var table: [String: Definition] = [
            "Enter": .init(key: "Enter", code: "Enter", keyCode: 13, text: "\r"), "Tab": .init(key: "Tab", code: "Tab", keyCode: 9, text: nil),
            "Backspace": .init(key: "Backspace", code: "Backspace", keyCode: 8, text: nil), "Delete": .init(key: "Delete", code: "Delete", keyCode: 46, text: nil),
            "Escape": .init(key: "Escape", code: "Escape", keyCode: 27, text: nil), "Space": .init(key: " ", code: "Space", keyCode: 32, text: " "),
            "ArrowUp": .init(key: "ArrowUp", code: "ArrowUp", keyCode: 38, text: nil), "ArrowDown": .init(key: "ArrowDown", code: "ArrowDown", keyCode: 40, text: nil),
            "ArrowLeft": .init(key: "ArrowLeft", code: "ArrowLeft", keyCode: 37, text: nil), "ArrowRight": .init(key: "ArrowRight", code: "ArrowRight", keyCode: 39, text: nil),
            "Home": .init(key: "Home", code: "Home", keyCode: 36, text: nil), "End": .init(key: "End", code: "End", keyCode: 35, text: nil),
            "PageUp": .init(key: "PageUp", code: "PageUp", keyCode: 33, text: nil), "PageDown": .init(key: "PageDown", code: "PageDown", keyCode: 34, text: nil),
            "Insert": .init(key: "Insert", code: "Insert", keyCode: 45, text: nil),
            "Alt": .init(key: "Alt", code: "AltLeft", keyCode: 18, text: nil), "Control": .init(key: "Control", code: "ControlLeft", keyCode: 17, text: nil),
            "Meta": .init(key: "Meta", code: "MetaLeft", keyCode: 91, text: nil), "Shift": .init(key: "Shift", code: "ShiftLeft", keyCode: 16, text: nil),
        ]
        for n in 1...12 { table["F\(n)"] = .init(key: "F\(n)", code: "F\(n)", keyCode: 111 + n, text: nil) }
        table["Esc"] = table["Escape"]
        table["Up"] = table["ArrowUp"]
        table["Down"] = table["ArrowDown"]
        table["Left"] = table["ArrowLeft"]
        table["Right"] = table["ArrowRight"]
        table["Return"] = table["Enter"]
        return table
    }()

    static func definition(_ name: String) -> Definition? {
        if let named = named[name] { return named }
        guard name.count == 1, let character = name.first else { return nil }
        let upper = String(character).uppercased()
        if character.isLetter, character.isASCII {
            return .init(key: String(character), code: "Key\(upper)", keyCode: Int(upper.unicodeScalars.first!.value), text: String(character))
        }
        if character.isNumber, character.isASCII {
            return .init(key: String(character), code: "Digit\(character)", keyCode: Int(character.unicodeScalars.first!.value), text: String(character))
        }
        let punctuation: [Character: (String, Int)] = [
            "-": ("Minus", 189), "=": ("Equal", 187), "[": ("BracketLeft", 219), "]": ("BracketRight", 221), "\\": ("Backslash", 220),
            ";": ("Semicolon", 186), "'": ("Quote", 222), ",": ("Comma", 188), ".": ("Period", 190), "/": ("Slash", 191), "`": ("Backquote", 192),
        ]
        if let (code, keyCode) = punctuation[character] { return .init(key: String(character), code: code, keyCode: keyCode, text: String(character)) }
        return .init(key: String(character), code: "", keyCode: 0, text: String(character))
    }

    /// macOS editing shortcuts are browser commands, not renderer key handling.
    static func commands(key: String, modifiers: Int) -> [String] {
        guard modifiers & 4 != 0 else { return [] }
        switch (key.lowercased(), modifiers & 8 != 0) {
        case ("a", false): return ["selectAll"]
        case ("c", false): return ["copy"]
        case ("x", false): return ["cut"]
        case ("v", false): return ["paste"]
        case ("z", false): return ["undo"]
        case ("z", true): return ["redo"]
        default: return []
        }
    }
}
