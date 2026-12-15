import Foundation
import VeilEngine
import VeilProtocol
import VeilSurfaces

extension HostContext {
    func vpBrowserSettings() -> VPBrowserHostSettings {
        let record = browser?.settingsStore.settings() ?? .default
        let defaultDir = browser?.defaultDownloadsDirectory ?? NSTemporaryDirectory()
        return .with {
            $0.downloadDirectory = record.downloadDirectory
            $0.defaultDownloadDirectory = defaultDir
            $0.webmcpEnabled = record.webMcpEnabled
            $0.defaultBrowsePolicy = Self.vpBrowserPolicy(record.defaultBrowsePolicy)
            $0.defaultDownloadPolicy = Self.vpBrowserPolicy(record.defaultDownloadPolicy)
            $0.siteRules = record.siteRules.map { rule in
                .with {
                    $0.pattern = rule.pattern
                    $0.browse = rule.browse.map(Self.vpBrowserPolicy) ?? .unspecified
                    $0.download = rule.download.map(Self.vpBrowserPolicy) ?? .unspecified
                    $0.webmcp = rule.webmcp.map(Self.vpBrowserPolicy) ?? .unspecified
                }
            }
            $0.permissionDefaults = record.permissionDefaults.mapValues(Self.vpBrowserPolicy)
            $0.permissionOverrides = record.permissionOverrides.map { override in
                .with {
                    $0.origin = override.origin
                    $0.permission = override.permission
                    $0.policy = Self.vpBrowserPolicy(override.policy)
                }
            }
        }
    }

    func applyBrowserSettings(_ vp: VPBrowserHostSettings) async throws {
        guard let settingsStore = browser?.settingsStore else { return }
        let current = settingsStore.settings()
        let next = BrowserHostSettingsRecord(
            downloadDirectory: vp.downloadDirectory,
            webMcpEnabled: vp.hasWebmcpEnabled ? vp.webmcpEnabled : current.webMcpEnabled,
            defaultBrowsePolicy: Self.browserPolicySetting(vp.defaultBrowsePolicy) ?? current.defaultBrowsePolicy,
            defaultDownloadPolicy: Self.browserPolicySetting(vp.defaultDownloadPolicy) ?? current.defaultDownloadPolicy,
            siteRules: vp.siteRules.map { rule in
                BrowserSiteRuleRecord(
                    pattern: rule.pattern,
                    browse: Self.browserPolicySetting(rule.browse),
                    download: Self.browserPolicySetting(rule.download),
                    webmcp: Self.browserPolicySetting(rule.webmcp)
                )
            },
            permissionDefaults: vp.permissionDefaults.compactMapValues(Self.browserPolicySetting),
            permissionOverrides: vp.permissionOverrides.compactMap { item in
                guard let policy = Self.browserPolicySetting(item.policy) else { return nil }
                return BrowserPermissionOverrideRecord(origin: item.origin, permission: item.permission, policy: policy)
            }
        )
        try settingsStore.setSettings(next)
        await browser?.refreshPolicies()
    }

    static func vpBrowserPolicy(_ policy: BrowserPolicySetting) -> VPBrowserPolicy {
        switch policy {
        case .ask: .ask
        case .allow: .allow
        case .deny: .deny
        }
    }

    static func browserPolicySetting(_ policy: VPBrowserPolicy) -> BrowserPolicySetting? {
        switch policy {
        case .ask: .ask
        case .allow: .allow
        case .deny: .deny
        case .unspecified, .UNRECOGNIZED: nil
        }
    }
}

/// The VP calls of one feature, with exactly the host services they use.
struct SurfaceDataRoutes {
    let browser: BrowserService?

    init(_ host: HostContext) {
        browser = host.browser
    }

    /// Routes for surfaceDataClear, surfaceDataList.
    static func register(_ routes: inout HostRouter.Builder) {
        routes.on(.surfaceDataList) { host, request, call in try await Self(host).handleSurfaceDataList(request, call) }
        routes.on(.surfaceDataClear) { host, request, call in try await Self(host).handleSurfaceDataClear(request, call) }
    }

    func handleSurfaceDataList(_ request: VPSurfaceDataListRequest, _ call: CallContext) async throws -> VPSurfaceDataListResponse {
        let limit = request.limit == 0 ? 200 : Int(request.limit)
        let history = browser?.dataStore.listHistory(query: request.query, limit: limit) ?? []
        let downloads = browser?.dataStore.listDownloads(query: request.query, limit: limit) ?? []
        return VPSurfaceDataListResponse.with {
            $0.kernelAvailable = browser?.isAvailable ?? false
            $0.history = history.map { entry in
                .with {
                    $0.id = entry.id
                    $0.url = entry.url
                    $0.title = entry.title
                    $0.visitedAtMs = entry.visitedAtMs
                    $0.visitCount = entry.visitCount
                }
            }
            $0.downloads = downloads.map { entry in
                .with {
                    $0.id = entry.id
                    $0.name = entry.name
                    $0.path = entry.path
                    $0.url = entry.url
                    $0.state = entry.state
                    $0.receivedBytes = entry.receivedBytes
                    $0.totalBytes = entry.totalBytes
                    $0.createdAtMs = entry.createdAtMs
                }
            }
        }
    }

    func handleSurfaceDataClear(_ request: VPSurfaceDataClearRequest, _ call: CallContext) async throws -> VPSurfaceDataClearResponse {
        let outcome = await browser?.clearData(
            clearHistory: request.clearHistory_p,
            clearDownloads: request.clearDownloads_p,
            clearSiteData: request.clearSiteData_p,
            deleteHistoryIDs: request.deleteHistoryIds,
            deleteDownloadIDs: request.deleteDownloadIds
        ) ?? (removedHistory: 0, removedDownloads: 0, clearedSiteData: false)
        return VPSurfaceDataClearResponse.with {
            $0.removedHistory = UInt32(outcome.removedHistory)
            $0.removedDownloads = UInt32(outcome.removedDownloads)
            $0.clearedSiteData = outcome.clearedSiteData
        }
    }
}
