import Foundation
import os
import VeilEngine

/// One MIME entry in the virtual browser session clipboard.
public struct ClipboardEntry: Sendable, Equatable {
    public var mimeType: String
    public var text: String?
    public var base64: String?

    public init(mimeType: String, text: String? = nil, base64: String? = nil) {
        self.mimeType = mimeType
        self.text = text
        self.base64 = base64
    }

    var byteCount: Int { (text?.utf8.count ?? 0) + (base64?.utf8.count ?? 0) }
}

/// One item in the virtual browser session clipboard.
public struct ClipboardItem: Sendable, Equatable {
    public var entries: [ClipboardEntry]

    public init(entries: [ClipboardEntry]) {
        self.entries = entries
    }

    var byteCount: Int { entries.reduce(0) { $0 + $1.byteCount } }
}

/// Thread-isolated in-memory virtual clipboard (§7.2.11: never touches macOS NSPasteboard).
public final class ThreadClipboardStore: Sendable {
    static let maxTotalBytes = 2 * 1024 * 1024

    private let itemsByThread = OSAllocatedUnfairLock(initialState: [ThreadID: [ClipboardItem]]())

    public init() {}

    public func read(thread: ThreadID) -> [ClipboardItem] {
        itemsByThread.withLock { $0[thread] ?? [] }
    }

    public func readText(thread: ThreadID) -> String {
        let items = read(thread: thread)
        for item in items {
            if let plain = item.entries.first(where: { $0.mimeType == "text/plain" })?.text { return plain }
            if let anyText = item.entries.first(where: { $0.text != nil })?.text { return anyText }
        }
        return ""
    }

    public func write(thread: ThreadID, items: [ClipboardItem]) throws {
        let total = items.reduce(0) { $0 + $1.byteCount }
        guard total <= Self.maxTotalBytes else {
            throw StepFailure("invalid_argument", ["field": "items", "expected": "clipboard payload <= 2 MiB"])
        }
        itemsByThread.withLock { $0[thread] = items }
    }

    public func writeText(thread: ThreadID, text: String) throws {
        try write(thread: thread, items: [ClipboardItem(entries: [ClipboardEntry(mimeType: "text/plain", text: text)])])
    }

    public func clear(thread: ThreadID) {
        _ = itemsByThread.withLock { $0.removeValue(forKey: thread) }
    }
}
