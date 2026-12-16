import Foundation
import SwiftUI
import VeilProtocol
import VeilUI

struct ProjectSheetItem: Identifiable {
    let project: VPProject
    var id: String { project.id }
}

/// Renames a project's display name in Veil without touching its folder on disk.
struct RenameProjectSheet: View {
    @Environment(HostStore.self) private var host
    @Environment(\.dismiss) private var dismiss
    let project: VPProject
    @State private var name = ""
    @State private var saving = false
    @State private var errorText: String?
    @FocusState private var nameFocused: Bool

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSave: Bool { !saving && !trimmed.isEmpty && trimmed != project.name }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "folder")
                    .font(.system(size: 18))
                    .foregroundStyle(VeilTheme.secondaryText)
                    .frame(width: 26, height: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text("sidebar.project.rename.title")
                        .font(.headline)
                        .foregroundStyle(VeilTheme.primaryText)
                    if !project.rootPath.isEmpty {
                        let label = project.displayName(in: host.shell.projects)
                        Text(verbatim: project.rootPath)
                            .font(.caption.monospaced())
                            .foregroundStyle(VeilTheme.secondaryText)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(Text(verbatim: project.rootPath))
                            .accessibilityLabel(Text(verbatim: "\(label), \(project.rootPath)"))
                    }
                }
            }

            TextField("sidebar.project.rename.name", text: $name, prompt: Text("sidebar.project.rename.placeholder"))
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .onSubmit { save() }

            Text("sidebar.project.rename.note")
                .font(.callout)
                .foregroundStyle(VeilTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)

            if let errorText {
                Text(verbatim: errorText)
                    .font(.callout)
                    .foregroundStyle(VeilTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("setup.confirm.cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("sidebar.project.rename.save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(22)
        .frame(width: 420)
        .onAppear {
            name = project.name
            nameFocused = true
        }
    }

    private func save() {
        guard !saving, !trimmed.isEmpty else { return }
        if trimmed == project.name {
            dismiss()
            return
        }
        saving = true
        errorText = nil
        Task {
            defer { saving = false }
            do {
                _ = try await host.renameProject(id: project.id, name: trimmed)
                dismiss()
            } catch let error as VPRemoteError {
                errorText = ErrorText.describe(error.error)
            } catch {
                errorText = VeilLabels.error(VPVeilError(code: VPErrorCode.connectionClosed))
            }
        }
    }
}
