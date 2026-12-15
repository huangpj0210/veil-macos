import SwiftUI
import UniformTypeIdentifiers
import VeilProtocol
import VeilUI

private struct LocalReport: FileDocument {
    static var readableContentTypes: [UTType] { [.json, .plainText] }
    var data: Data
    init(_ data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = bytes
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

struct DiagnosticExport: View {
    @Environment(HostStore.self) private var host
    let collect: () async -> String
    @State private var content = Data()
    @State private var exporting = false
    @State private var failed = false

    @State private var report = VPTraceReport()
    @State private var selected: UInt32 = 0
    @State private var busy = false

    private var supported: Bool { (host.surfaceClient != nil) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if supported {
                Divider()
                Text("diagnostic.trace").font(.headline)
                Text("diagnostic.tracePrivacy").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(report.enabled ? LocalizedStringKey("diagnostic.stop") : LocalizedStringKey("diagnostic.start")) {
                        configure(enabled: !report.enabled)
                    }
                    if report.enabled {
                        let remaining = Duration.seconds(Int64(report.secondsRemaining))
                        Text(remaining.formatted(.units(allowed: [.minutes, .seconds], width: .abbreviated)))
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    if !report.streams.isEmpty {
                        Button("diagnostic.clear") { configure(enabled: false, clear: true) }
                    }
                }.buttonStyle(SecondaryCapsuleStyle())
                if !report.streams.isEmpty {
                    Picker("diagnostic.include", selection: $selected) {
                        Text("diagnostic.all").tag(UInt32(0))
                        ForEach(report.streams, id: \.ordinal) { stream in
                            Text(verbatim: "#\(stream.ordinal) · \(VeilLabels.driver(stream.driver)) · \(stream.total.formatted())")
                                .tag(stream.ordinal)
                        }
                    }.fixedSize()
                }
            }
            HStack {
                Button("diagnostic.export") { export() }.buttonStyle(SecondaryCapsuleStyle())
                if busy { ProgressView().controlSize(.small) }
                Text("diagnostic.privacy").font(.caption).foregroundStyle(.secondary)
            }
            if failed { Text("audit.failed").foregroundStyle(.orange) }
        }
        .disabled(busy)
        .task(id: supported) {
            guard supported else { report = VPTraceReport(); selected = 0; return }
            while !Task.isCancelled {
                if !busy { await refresh() }
                do { try await Task.sleep(for: report.enabled ? .seconds(2) : .seconds(10)) }
                catch { return }
            }
        }
        .fileExporter(isPresented: $exporting, document: LocalReport(content), contentType: .plainText,
                      defaultFilename: "Veil-Diagnostics") { outcome in
            content = Data()
            if case .failure = outcome { failed = true }
        }
    }

    private func configure(enabled: Bool, clear: Bool = false) {
        busy = true
        Task {
            defer { busy = false }
            let result: VPEmpty? = await host.call(.traceCapture, VPTraceCapture.with { $0.enabled = enabled; $0.clear = clear })
            guard result != nil else { return }
            if enabled || clear { selected = 0 }
            await refresh()
        }
    }

    private func refresh() async {
        guard let current: VPTraceReport = try? await host.request(.traceReport, VPTraceQuery()), !Task.isCancelled else { return }
        report = current
        if !current.streams.contains(where: { $0.ordinal == selected }) { selected = 0 }
    }

    private func export() {
        busy = true
        failed = false
        let stream = selected
        let include = supported && (report.enabled || !report.streams.isEmpty)
        Task {
            defer { busy = false }
            do {
                var summary = await collect()
                if include {
                    var snapshot: VPTraceReport = try await host.request(.traceReport, VPTraceQuery.with { $0.includeFrames = true })
                    if stream != 0 {
                        snapshot.streams.removeAll { $0.ordinal != stream }
                        guard !snapshot.streams.isEmpty else { failed = true; return }
                    }
                    summary += "\ntrace=" + (try snapshot.jsonString())
                }
                content = Data(summary.utf8)
                exporting = true
            } catch { failed = true }
        }
    }
}

struct AuditSettings: View {
    @Environment(HostStore.self) private var host
    @State private var entries = [VPAuditEntry]()
    @State private var cursor: UInt64 = 0
    @State private var loading = false
    @State private var failed = false
    @State private var exporting = false
    @State private var content = Data()

    var body: some View {
        SettingsCard(title: "audit.title", subtitle: "audit.privacy", scope: .host) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Button("audit.refresh") { Task { await load(from: 0) } }
                    Button("audit.export") { Task { await export() } }.disabled(entries.isEmpty)
                    if loading { ProgressView().controlSize(.small) }
                }.buttonStyle(SecondaryCapsuleStyle()).disabled(loading)
                if failed { Text("audit.failed").foregroundStyle(.orange) }
                if entries.isEmpty && !loading && !failed { Text("audit.empty").foregroundStyle(.secondary) }
                ForEach(entries, id: \.seq) { entry in
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(verbatim: kind(entry.kind)).fontWeight(.medium)
                            if entry.risk == "high" { Text(verbatim: VeilLabels.risk(.high)).foregroundStyle(.orange) }
                            Spacer()
                            Text(verbatim: label(entry.source)).foregroundStyle(.secondary)
                            Text(Date(timeIntervalSince1970: Double(entry.timeMs) / 1000), format: .dateTime.month().day().hour().minute().second())
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        HStack {
                            if !entry.previous.isEmpty {
                                Text(verbatim: label(entry.previous))
                                Image(systemName: "arrow.right")
                            }
                            Text(verbatim: label(entry.outcome))
                            if !entry.commandSummary.isEmpty { Text(verbatim: entry.commandSummary).font(.body.monospaced()) }
                            Spacer()
                            if let thread = host.shell.threads[entry.threadID] {
                                Button { host.show(thread: entry.threadID) } label: {
                                    Text(verbatim: VeilLabels.title(thread)).lineLimit(1)
                                }.buttonStyle(.link)
                            }
                        }
                    }.font(.callout)
                }
                if cursor > 0 {
                    Button("audit.more") { Task { await load(from: cursor) } }.disabled(loading)
                }
            }
        }
        .task { await load(from: 0) }
        .fileExporter(isPresented: $exporting, document: LocalReport(content), contentType: .json,
                      defaultFilename: "Veil-Audit") { outcome in
            if case .failure = outcome { failed = true }
            content = Data()
        }
    }

    private func load(from: UInt64) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let page: VPAuditPage = try await host.request(.auditList, VPAuditQuery.with { $0.before = from; $0.limit = 10 })
            if from == 0 { entries = [] }
            entries += page.entries
            cursor = page.next
            failed = false
        } catch { failed = true }
    }

    private func export() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            var before: UInt64 = 0
            var json = Data("[".utf8)
            repeat {
                let page: VPAuditPage = try await host.request(.auditList, VPAuditQuery.with { $0.before = before; $0.limit = 500 })
                for entry in page.entries {
                    if json.count > 1 { json.append(44) }
                    json.append(try entry.jsonUTF8Data())
                }
                before = page.next
            } while before != 0
            json.append(93)
            content = json
            failed = false
            exporting = true
        } catch { failed = true }
    }

    private func kind(_ value: String) -> String {
        switch value {
        case "commandApproval": VeilLabels.requestKind(.commandApproval)
        case "fileChangeApproval": VeilLabels.requestKind(.fileChangeApproval)
        case "permissionApproval": VeilLabels.requestKind(.permissionApproval)
        case "mcpElicitation": VeilLabels.requestKind(.mcpElicitation)
        case "question": VeilLabels.requestKind(.question)
        case "gate": VeilLabels.requestKind(.gate)
        case "switchSuggestion": VeilLabels.requestKind(.switchSuggestion)
        case "browserHandoff": VeilLabels.requestKind(.browserHandoff)
        case "browserSite": VeilLabels.requestKind(.browserSite)
        case "browserPermission": VeilLabels.requestKind(.browserPermission)
        case "surfaceAccess": VeilLabels.requestKind(.surfaceAccess)
        default: label(value)
        }
    }

    private func label(_ value: String) -> String {
        switch value {
        case "mac": String(localized: "audit.value.mac")
        case "cli": String(localized: "audit.value.cli")
        case "notification": String(localized: "audit.value.notification")
        case "system": String(localized: "audit.value.system")
        case "local": String(localized: "audit.value.local")
        case "device": String(localized: "audit.value.device")
        case "agent": String(localized: "audit.value.agent")
        case "accept": String(localized: "audit.value.accept")
        case "acceptForSession": String(localized: "audit.value.acceptForSession")
        case "decline": String(localized: "audit.value.decline")
        case "declineForSession": String(localized: "audit.value.declineForSession")
        case "cancel": String(localized: "audit.value.cancel")
        case "cancelled": String(localized: "audit.value.cancelled")
        case "answer": String(localized: "audit.value.answer")
        case "none": String(localized: "audit.value.none")
        case "implicit": String(localized: "audit.value.implicit")
        case "takeover": String(localized: "audit.value.takeover")
        case "handoff": String(localized: "audit.value.handoff")
        case "human": String(localized: "audit.value.human")
        case "browserControl": String(localized: "audit.value.browserControl")
        case "deviceControl": String(localized: "audit.value.deviceControl")
        default: String(localized: "audit.value.unknown")
        }
    }
}
