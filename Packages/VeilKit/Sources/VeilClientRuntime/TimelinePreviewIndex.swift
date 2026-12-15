import VeilProtocol

/// Maintains the reverse-ordered index of truncated, searchable timeline preview item IDs.
public enum TimelinePreviewIndex {
    /// Appends truncated searchable preview item IDs from an ascending older history page
    /// in reverse order onto an already reverse-ordered index, without traversing existing IDs.
    public static func appendOlder(_ older: [VPItem], to ids: inout [String]) {
        for item in older.reversed() where isSearchablePreview(item) {
            ids.append(item.id)
        }
    }

    /// Overlapping or reordered pages may contain stale previews of full bodies.
    /// In that case rebuild from the resolved model, never from the raw page.
    public static func update(_ ids: inout [String], model: ThreadModel, prepending older: [VPItem]?) {
        if let older {
            appendOlder(older, to: &ids)
        } else {
            ids = model.order.reversed().filter { id in
                model.items[id].map(isSearchablePreview) == true
            }
        }
    }

    private static func isSearchablePreview(_ item: VPItem) -> Bool {
        guard item.textTruncated else { return false }
        switch item.kind {
        case .userMessage, .assistantMessage, .reasoning, .webSearch:
            return true
        default:
            return false
        }
    }
}
