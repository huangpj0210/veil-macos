import Foundation
import os
import SwiftProtobuf
import VeilEngine
import VeilProtocol
import VeilProviders
import VeilSurfaces
import VeilSystem
import VeilToolchain
import VeilWorkspace

extension HostContext {
    /// Routes for diagnostics, audit, host info, settings and the doctor.
    static func registerHost(_ routes: inout HostRouter.Builder) {
        routes.on(.traceCapture) { host, request, call in try await host.handleTraceCapture(request, call) }
        routes.on(.traceReport) { host, request, call in try await host.handleTraceReport(request, call) }
        routes.on(.auditList) { host, request, call in try await host.handleAuditList(request, call) }
        routes.on(.hostInfo) { host, request, call in try await host.handleHostInfo(request, call) }
        routes.on(.hostDatabaseArchive) { host, request, call in try await host.handleHostDatabaseArchive(request, call) }
        routes.on(.settingsGet) { host, request, call in try await host.handleSettingsGet(request, call) }
        routes.on(.settingsPut) { host, request, call in try await host.handleSettingsPut(request, call) }
        routes.on(.doctorRun) { host, request, call in try await host.handleDoctorRun(request, call) }
    }

    func handleTraceCapture(_ input: VPTraceCapture, _ call: CallContext) async throws -> VPEmpty {
        diagnostics.configure(enabled: input.enabled, clear: input.clear)
        return VPEmpty()
    }

    func handleTraceReport(_ query: VPTraceQuery, _ call: CallContext) async throws -> VPTraceReport {
        return diagnostics.report(includeFrames: query.includeFrames)
    }

    func handleAuditList(_ query: VPAuditQuery, _ call: CallContext) async throws -> VPAuditPage {
        try store.auditEntries(before: query.before, limit: query.limit)
    }

    func handleHostInfo(_ _: VPEmpty, _ call: CallContext) async throws -> VPHostInfo {
        let power = await power.snapshot()
        return VPHostInfo.with {
            $0.power = power
            $0.hostID = hostID
            $0.hostName = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
            $0.appVersion = appVersion
            $0.protocolVersion = VPProtocol.current
            $0.startedAtMs = VPMap.millis(startedAt)
        }
    }

    func handleHostDatabaseArchive(_ _: VPEmpty, _ call: CallContext) async throws -> VPHostDatabaseArchiveResponse {
        // Only applicable while serving `IncompatibleDatabaseGate`; a running host's DB is already compatible.
        throw DomainError(VPErrorCode.invalidArgument, ["field": "database"])
    }

    func handleSettingsGet(_ _: VPEmpty, _ call: CallContext) async throws -> VPHostSettings {
        return await settings()
    }

    func handleSettingsPut(_ request: VPSettingsPutRequest, _ call: CallContext) async throws -> VPHostSettings {
        if request.hasSettings {
            if request.settings.hasSummaryMode, !["device", "utility", "off"].contains(request.settings.summaryMode) {
                throw DomainError(VPErrorCode.invalidArgument, ["field": "summary_mode"])
            }
            let sleep = request.settings.sleepPolicy
            guard [.active, .pluggedIn, .never, .unspecified].contains(sleep) else { throw DomainError(VPErrorCode.invalidArgument) }
            let global = Int(request.settings.globalConcurrency), perProject = Int(request.settings.perProjectConcurrency)
            let updateLimits = global != 0 || perProject != 0
            let language: ReplyLanguagePreference? = request.settings.replyLanguage != .unspecified
                ? Self.replyLanguagePreference(request.settings.replyLanguage)
                : nil
            if updateLimits || language != nil {
                _ = try await submit(
                    .updateHostSettings(
                        globalConcurrency: updateLimits ? global : nil,
                        perProjectConcurrency: updateLimits ? perProject : nil,
                        replyLanguage: language
                    ),
                    commandID: call.commandID,
                    origin: .local
                )
                if updateLimits {
                    try store.setSetting(Self.limitsKey, Limits(global: global, perProject: perProject))
                }
                if let language {
                    try store.setSetting(Self.replyLanguageKey, language)
                }
            }
            if let accessStore = browser?.accessStore {
                var modes = accessStore.modes()
                if request.settings.browserAccess != .unspecified { modes.browser = Self.surfaceAccessMode(request.settings.browserAccess) }
                if request.settings.deviceAccess != .unspecified { modes.device = Self.surfaceAccessMode(request.settings.deviceAccess) }
                try accessStore.setModes(modes)
            }
            if request.settings.hasSummaryMode { try store.setSetting("host.summary_mode", request.settings.summaryMode) }
            if sleep != .unspecified {
                try store.setSetting(HostPower.key, sleep.rawValue)
                await power.configure(sleep)
            }
            if request.settings.hasCleanupMergedWorktrees {
                try store.setSetting("workspace.cleanup_merged", request.settings.cleanupMergedWorktrees)
            }
            if request.settings.hasBrowserSettings {
                try await applyBrowserSettings(request.settings.browserSettings)
            }
        }
        if !request.revokeGrants.isEmpty, let accessStore = browser?.accessStore {
            for grant in request.revokeGrants {
                if let kind = SurfaceAccessKind(rawValue: grant.kind), !grant.scope.isEmpty {
                    accessStore.revoke(kind: kind, scope: grant.scope)
                } else if !grant.scope.isEmpty {
                    accessStore.revokeScope(grant.scope)
                }
            }
        }
        return await settings()
    }

    func handleDoctorRun(_ _: VPEmpty, _ call: CallContext) async throws -> VPDoctorRunResponse {
        return VPDoctorRunResponse.with { $0.checks = [] }.with(checks: await Doctor(host: self).run())
    }
}
