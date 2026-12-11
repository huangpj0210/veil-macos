import Foundation

/// Dotted numeric versions as printed by CLIs ("codex-cli 0.147.0", "grok 1.0.92 (b06756f)").
public struct SemanticVersion: Comparable, Sendable, Codable, CustomStringConvertible {
    public let components: [Int]
    public let prerelease: String?

    public init?(_ text: String) {
        for match in text.matches(of: /(\d+(?:\.\d+)+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?/) {
            let start = match.range.lowerBound
            let validBefore: Bool = if start == text.startIndex {
                true
            } else {
                switch text[text.index(before: start)] {
                case "v", "V":
                    text.index(before: start) == text.startIndex || text[text.index(before: text.index(before: start))].isWhitespace
                case let c where c.isWhitespace || c == "(" || c == "[" || c == "/":
                    true
                default:
                    false
                }
            }
            let end = match.range.upperBound
            let validAfter = end == text.endIndex || {
                let c = text[end]
                return c.isWhitespace || c == ")" || c == "]" || c == ","
            }()
            guard validBefore && validAfter else { continue }
            let parts = match.output.1.split(separator: ".")
            var parsed: [Int] = []
            parsed.reserveCapacity(parts.count)
            var overflowed = false
            for part in parts {
                guard let number = Int(part) else {
                    overflowed = true
                    break
                }
                parsed.append(number)
            }
            guard !overflowed, !parsed.isEmpty else { continue }
            components = parsed
            prerelease = match.output.2.map(String.init)
            return
        }
        return nil
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        for index in 0..<max(lhs.components.count, rhs.components.count) {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left != right { return left < right }
        }
        switch (lhs.prerelease, rhs.prerelease) {
        case (.some, .none): return true
        case (.none, .some): return false
        case let (.some(a), .some(b)): return comparePrerelease(a, b)
        case (.none, .none): return false
        }
    }

    private static func comparePrerelease(_ lhs: String, _ rhs: String) -> Bool {
        let aParts = lhs.split(separator: ".", omittingEmptySubsequences: false)
        let bParts = rhs.split(separator: ".", omittingEmptySubsequences: false)
        for index in 0..<min(aParts.count, bParts.count) {
            let a = aParts[index]
            let b = bParts[index]
            if a == b { continue }
            let aNum = a.allSatisfy(\.isASCII) && a.allSatisfy(\.isNumber) ? Int(a) : nil
            let bNum = b.allSatisfy(\.isASCII) && b.allSatisfy(\.isNumber) ? Int(b) : nil
            switch (aNum, bNum) {
            case let (.some(an), .some(bn)): return an < bn
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return a < b
            }
        }
        return aParts.count < bParts.count
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { !(lhs < rhs) && !(rhs < lhs) }

    public var description: String {
        let base = components.map(String.init).joined(separator: ".")
        return prerelease.map { "\(base)-\($0)" } ?? base
    }
}
