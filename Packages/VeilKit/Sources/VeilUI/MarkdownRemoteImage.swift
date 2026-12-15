import SwiftUI
import AppKit

public struct RemoteMarkdownImage: Equatable, Hashable, Sendable {
    public let alt: String
    public let url: URL

    public init(alt: String, url: URL) {
        self.alt = alt
        self.url = url
    }
}

/// Extracts `![alt](https://...)` / `![alt](http://...)` image references so remote
/// images are never fetched automatically when rendering Markdown (SEC-06).
public enum MarkdownRemoteImages {
    public static func extract(from text: String) -> [RemoteMarkdownImage] {
        var results: [RemoteMarkdownImage] = []
        var seen: Set<URL> = []
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index] == "!" else {
                index = text.index(after: index)
                continue
            }
            let afterBang = text.index(after: index)
            guard afterBang < text.endIndex, text[afterBang] == "[" else {
                index = afterBang
                continue
            }
            guard let closeBracket = text[text.index(after: afterBang)...].firstIndex(of: "]") else {
                break
            }
            let afterBracket = text.index(after: closeBracket)
            guard afterBracket < text.endIndex, text[afterBracket] == "(",
                  let closeParen = text[text.index(after: afterBracket)...].firstIndex(of: ")") else {
                index = afterBang
                continue
            }
            let alt = String(text[text.index(after: afterBang)..<closeBracket])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var rawURL = String(text[text.index(after: afterBracket)..<closeParen])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let space = rawURL.firstIndex(where: { $0.isWhitespace }) {
                rawURL = String(rawURL[..<space])
            }
            if let url = URL(string: rawURL),
               let scheme = url.scheme?.lowercased(),
               (scheme == "https" || scheme == "http"),
               let host = url.host, !host.isEmpty,
               seen.insert(url).inserted {
                results.append(RemoteMarkdownImage(alt: alt, url: url))
            }
            index = text.index(after: closeParen)
        }
        return results
    }
}

/// Click-to-load container for remote HTTP(S) Markdown images (SEC-06).
/// Never issues a network request until the user explicitly activates the load button.
struct MarkdownRemoteImageCard: View {
    let image: RemoteMarkdownImage
    @State private var loading = false
    @State private var failed = false
    @State private var loadedImage: NSImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let loadedImage {
                Image(nsImage: loadedImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 520, maxHeight: 360, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
            } else {
                placeholderCard
            }
        }
    }

    private var placeholderCard: some View {
        HStack(spacing: 10) {
            Image(systemName: "photo")
                .font(.system(size: 13))
                .foregroundStyle(VeilTheme.secondaryText)

            VStack(alignment: .leading, spacing: 2) {
                if !image.alt.isEmpty {
                    Text(verbatim: image.alt)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(VeilTheme.primaryText)
                        .lineLimit(1)
                }
                Text(verbatim: image.url.host ?? image.url.absoluteString)
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if failed {
                Text("markdown.remote_image.failed")
                    .font(.system(size: 11))
                    .foregroundStyle(VeilTheme.warning)
            }

            if loading {
                ProgressView().controlSize(.mini)
            } else {
                Button(failed ? LocalizedStringKey("conversation.retry") : LocalizedStringKey("markdown.remote_image.load")) {
                    Task { await fetchImage() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(VeilTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
    }

    @MainActor
    private func fetchImage() async {
        guard !loading else { return }
        loading = true
        failed = false
        defer { loading = false }
        do {
            let (data, response) = try await URLSession.shared.data(from: image.url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                failed = true
                return
            }
            guard data.count <= 10 * 1024 * 1024, let img = NSImage(data: data) else {
                failed = true
                return
            }
            loadedImage = img
        } catch {
            failed = true
        }
    }
}
