import SwiftUI
import VeilClientRuntime
import VeilUI

struct ReleaseCheckRow: View {
    @State private var checking = false
    @State private var result: ReleaseCheck.Outcome?
    @State private var failed = false

    private let source = ReleaseCheck(
        repository: Bundle.main.object(forInfoDictionaryKey: "VeilReleaseRepository") as? String ?? "",
        installed: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    )

    var body: some View {
        if let source {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Button("release.check") { checking = true }.disabled(checking)
                    if checking { ProgressView().controlSize(.small) }
                    if failed { Text("release.failed").foregroundStyle(.orange) }
                    switch result {
                    case .current:
                        Text("release.current").foregroundStyle(.secondary)
                    case let .available(version, page):
                        Button {
                            SafeExternalOpen.open(page)
                        } label: {
                            HStack { Text("release.view"); Text(verbatim: version) }
                        }.buttonStyle(.link)
                    case nil:
                        EmptyView()
                    }
                }
                HStack {
                    Text("release.public")
                    Text(verbatim: source.repository)
                }.font(.caption).foregroundStyle(.secondary)
            }
            .task(id: checking) {
                guard checking else { return }
                result = nil
                failed = false
                do { result = try await source.check() }
                catch { failed = !Task.isCancelled }
                checking = false
            }
        } else {
            Text("release.unconfigured").font(.caption).foregroundStyle(.secondary)
        }
    }
}
