import SwiftUI
import VeilProtocol
import VeilUI

/// SRF-08: host-wide surface policies and remembered per-project/workspace consents.
struct SettingsSurfacesSection: View {
    @Binding var settings: VPHostSettings?
    let hostConnected: Bool
    let loading: Bool
    let save: (VPHostSettings) -> Void
    let revokeGrant: (String, String) -> Void
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsCard(
                title: "settings.surface_access",
                subtitle: "settings.surface_access.explain",
                scope: .host,
                requiresHost: true,
                hostConnected: hostConnected,
                loading: loading,
                retry: retry
            ) {
                if let settings {
                    SettingsRow(
                        "settings.surface_access.browser",
                        description: "settings.surface_access.browser.desc"
                    ) {
                        accessPicker("settings.surface_access.browser", selection: accessBinding(\.browserAccess))
                    }

                    Divider().overlay(VeilTheme.separator)

                    SettingsRow(
                        "settings.surface_access.device",
                        description: "settings.surface_access.device.desc"
                    ) {
                        accessPicker("settings.surface_access.device", selection: accessBinding(\.deviceAccess))
                    }

                    Divider().overlay(VeilTheme.separator)

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("settings.surface_grants.title")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(VeilTheme.primaryText)
                            Spacer(minLength: 0)
                            Text("settings.surface_grants.count \(settings.surfaceGrants.count)")
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.secondaryText)
                        }

                        if settings.surfaceGrants.isEmpty {
                            Text("settings.surface_grants.empty")
                                .font(.system(size: 12))
                                .foregroundStyle(VeilTheme.secondaryText)
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
                        } else {
                            VStack(spacing: 0) {
                                ForEach(Array(settings.surfaceGrants.enumerated()), id: \.offset) { index, grant in
                                    if index > 0 {
                                        Divider().overlay(VeilTheme.separator)
                                    }
                                    grantRow(grant)
                                }
                            }
                            .background(VeilTheme.background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(VeilTheme.border))
                        }
                    }
                }
            }
        }
    }

    private func accessPicker(_ label: LocalizedStringKey, selection: Binding<VPSurfaceAccess>) -> some View {
        Picker(label, selection: selection) {
            Text("settings.surface_access.mode.ask").tag(VPSurfaceAccess.ask)
            Text("settings.surface_access.mode.allow").tag(VPSurfaceAccess.allow)
            Text("settings.surface_access.mode.deny").tag(VPSurfaceAccess.deny)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .frame(width: 232)
    }

    private func grantRow(_ grant: VPSurfaceAccessGrant) -> some View {
        HStack(spacing: 10) {
            Text(grant.kind == "device" ? LocalizedStringKey("settings.surface_grants.kind.device") : LocalizedStringKey("settings.surface_grants.kind.browser"))
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(grant.kind == "device" ? VeilTheme.added : VeilTheme.accent)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    (grant.kind == "device" ? VeilTheme.added : VeilTheme.accent).opacity(0.12),
                    in: Capsule()
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: grant.label.isEmpty ? grant.scope : grant.label)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(VeilTheme.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: formattedTimestamp(grant.grantedAt))
                    .font(.system(size: 11.5).monospaced())
                    .foregroundStyle(VeilTheme.secondaryText)
            }

            Spacer(minLength: 8)

            Button("settings.surface_grants.revoke") {
                revokeGrant(grant.kind, grant.scope)
            }
            .buttonStyle(SecondaryCapsuleStyle())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func accessBinding(_ field: WritableKeyPath<VPHostSettings, VPSurfaceAccess>) -> Binding<VPSurfaceAccess> {
        Binding(
            get: { settings?[keyPath: field] ?? .ask },
            set: { value in
                guard var next = settings else { return }
                next[keyPath: field] = value
                save(next)
            }
        )
    }

    private func formattedTimestamp(_ iso: String) -> String {
        guard let date = ISO8601DateFormatter().date(from: iso) else { return iso }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}
