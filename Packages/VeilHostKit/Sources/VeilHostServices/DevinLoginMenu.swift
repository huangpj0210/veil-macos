import Foundation
import VeilProtocol

/// Devin 3000.17.20 sends synchronized PTY frames. After the first frame it
/// repaints only the old and new rows, in screen order (not selection order).
/// No cursor position or user keystroke is evidence of a selected option.
struct DevinLoginMenu {
    static let methods = ["Log in with browser", "Paste a token manually", "Log in with Windsurf for Enterprise"]
    static let enterprise = ["Log in with Windsurf", "Paste a Windsurf token manually"]
    private static let begin = Data("\u{1b}[?2026h".utf8)
    private static let end = Data("\u{1b}[?2026l".utf8)
    private var pending = Data()
    private var menu: [String] = []
    private var previous = ""
    private var showing = false
    private var awaitingMove = false

    mutating func moved() { awaitingMove = true }

    mutating func feed(_ bytes: Data, challenge: inout VPLoginChallenge) -> Bool {
        pending.append(bytes.suffix(32768))
        if pending.count > 32768 {
            pending.removeFirst(pending.count - 32768)
            menu = []
            previous = ""
        }
        while let end = pending.range(of: Self.end) {
            let frame = pending[..<end.lowerBound]
            let start = frame.range(of: Self.begin, options: .backwards)?.upperBound ?? frame.startIndex
            let body = String(decoding: frame[start...], as: UTF8.self)
            pending.removeSubrange(..<end.upperBound)
            parse(body, challenge: &challenge)
        }
        if showing && !pending.isEmpty {
            // No confirmation between a partial redraw and its closing marker.
            challenge.selection = ""
        }
        return showing
    }

    private mutating func parse(_ body: String, challenge: inout VPLoginChallenge) {
        let plain = body.replacingOccurrences(of: #"\x1b\[[0-?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
        let rows = plain.split(whereSeparator: \.isNewline).map {
            $0.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }.filter { !$0.isEmpty }
        guard !rows.isEmpty else {
            if showing && !awaitingMove { challenge.selection = previous }
            return
        }
        let full = rows.contains("How would you like to log in?")
        let marked = rows.filter { $0.hasPrefix("❭") }
        guard full || showing || !marked.isEmpty else { return }
        showing = true
        challenge = .with { $0.kind = .choice }
        let numbered = rows.filter { $0.first?.isNumber == true || $0.hasPrefix("❭") }
        let labels = numbered.map { $0.hasPrefix("❭ ") ? String($0.dropFirst(2)) : $0 }
        func expected(_ methods: [String]) -> [String] {
            methods.enumerated().map { "\($0.offset + 1) \($0.element)" }
        }
        if full || menu.isEmpty {
            menu = [Self.methods, Self.enterprise].first { expected($0) == labels } ?? []
            previous = ""
        }
        let known = expected(menu)
        guard !known.isEmpty, !labels.isEmpty, labels.allSatisfy(known.contains),
              Set(labels).count == labels.count else {
            menu = []
            previous = ""
            return
        }
        challenge.choices = menu
        let previousRepainted = menu.firstIndex(of: previous).map { labels.contains(known[$0]) } ?? false
        guard marked.count == 1, let selected = known.firstIndex(of: String(marked[0].dropFirst(2))),
              full || labels == known || previousRepainted else {
            previous = ""
            return
        }
        awaitingMove = false
        previous = menu[selected]
        challenge.selection = previous
    }
}
