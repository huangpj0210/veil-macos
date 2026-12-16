import SwiftUI
import VeilProtocol

struct RetryStatusView: View {
    let error: VPVeilError
    let failed: Bool
    @State private var now = Date.now

    private var deadline: Date? {
        guard !failed, let ms = error.args["retryAtMs"].flatMap(Int64.init), ms > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(ms) / 1000)
    }

    static func status(deadline: Date?, now: Date) -> String {
        if let deadline, deadline > now {
            let seconds = Int(ceil(deadline.timeIntervalSince(now)))
            return VeilLabels.string("retry.countdown \(String(seconds))")
        }
        return VeilLabels.string("tool.retry.running")
    }

    private var detail: String {
        let raw = (error.args["detail"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch raw.lowercased() {
        case "request timed out", "timeout", "request timeout", "request_timeout":
            return VeilLabels.string("retry.timeout")
        default: return raw
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            if failed {
                Image(systemName: "exclamationmark.triangle.fill")
            } else if let deadline, deadline > now {
                Image(systemName: "clock")
            } else {
                ProgressView().controlSize(.mini)
            }
            if !detail.isEmpty {
                Text(verbatim: detail).lineLimit(1).truncationMode(.tail)
                Text(verbatim: "·")
            }
            Text(verbatim: failed ? VeilLabels.string("retry.failed") : Self.status(deadline: deadline, now: now))
                .layoutPriority(2)
            if let attempt = error.args["attempt"].flatMap(Int.init), attempt > 0 {
                if let maximum = error.args["max"].flatMap(Int.init), maximum > 0 {
                    Text(verbatim: "(\(attempt)/\(maximum))")
                } else {
                    Text(verbatim: VeilLabels.string("error.provider.upstream_retrying.attempt \(String(attempt))"))
                }
            }
        }
        .font(.system(size: 13).monospacedDigit())
        .lineLimit(1)
        .foregroundStyle(failed ? VeilTheme.danger : VeilTheme.secondaryText)
        .help(error.args["detail"] ?? "")
        .accessibilityElement(children: .combine)
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: deadline) {
            now = .now
            guard let deadline else { return }
            while deadline > now {
                let remaining = deadline.timeIntervalSince(now)
                do { try await Task.sleep(for: .seconds(remaining - ceil(remaining) + 1)) }
                catch { return }
                now = .now
            }
        }
    }
}
