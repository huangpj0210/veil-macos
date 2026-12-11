import Foundation
import SQLite3
import VeilEngine
import VeilProtocol

/// PRV-09 read-only OpenCode Go subscription usage reader.
/// Reads OpenCode Go usage limits from local auth/db and queries the official usage endpoint
/// strictly inside the instance's verified isolated environment.
enum OpenCodeAccountUsage {
    private static let usageURL = URL(string: "https://opencode.ai/zen/go/v1/usage")!

    static func fetch(
        _ context: ProbeContext,
        httpFetch: UsageHTTPFetch = UsageHTTP.live
    ) async throws -> AccountInfo? {
        let env = context.environment
        let isolated = env["VEIL_AGENT_INSTANCE"] != nil
        let homeURL = try IsolatedStorage.verifiedHome(in: env)
        let boundaryURL = isolated ? homeURL.deletingLastPathComponent() : homeURL
        if isolated {
            guard boundaryURL.resolvingSymlinksInPath().standardizedFileURL.path == boundaryURL.standardizedFileURL.path else {
                throw ProviderFailure(VPErrorCode.isolationFailed)
            }
        }

        let dataURL: URL
        if let xdg = env["XDG_DATA_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !xdg.isEmpty {
            dataURL = try IsolatedStorage.resolvePath(xdg, inside: boundaryURL, isolated: isolated)
        } else {
            dataURL = homeURL.appendingPathComponent(".local/share", isDirectory: true)
            try IsolatedStorage.verifyAncestors(dataURL, inside: boundaryURL, isolated: isolated)
        }

        let opencodeDir = dataURL.appendingPathComponent("opencode", isDirectory: true)
        let authURL = opencodeDir.appendingPathComponent("auth.json")
        try IsolatedStorage.verifyAncestors(authURL, inside: boundaryURL, isolated: isolated)

        var keys: [String] = []
        let inlineAuth = env["OPENCODE_AUTH_CONTENT"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let dbFile = env["OPENCODE_DB"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let dbName = (dbFile?.isEmpty == false ? dbFile! : "opencode.db")

        if inlineAuth == nil || inlineAuth!.isEmpty, dbName != ":memory:" {
            let dbURL = opencodeDir.appendingPathComponent(dbName)
            try IsolatedStorage.verifyAncestors(dbURL, inside: boundaryURL, isolated: isolated)
            if let key = readStoredKey(at: dbURL, integrationID: "opencode"), !keys.contains(key) {
                keys.append(key)
            }
            if let key = readStoredKey(at: dbURL, integrationID: "opencode-go"), !keys.contains(key) {
                keys.append(key)
            }
        }

        let authJSON: JSONValue?
        if let inlineAuth, !inlineAuth.isEmpty {
            authJSON = try? JSONValue.parse(Data(inlineAuth.utf8))
        } else if let data = try IsolatedStorage.readRegularFile(authURL), !data.isEmpty {
            authJSON = try? JSONValue.parse(data)
        } else {
            authJSON = nil
        }

        if let goAuth = authJSON?["opencode-go"],
           goAuth["type"]?.string == "api",
           let key = goAuth["key"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
           !key.isEmpty {
            if !keys.contains(key) { keys.append(key) }
        } else if let envKey = env["OPENCODE_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !envKey.isEmpty,
                  !keys.contains(envKey) {
            keys.append(envKey)
        }

        guard !keys.isEmpty else { return nil }

        var lastResponse: (statusCode: Int, data: Data)?
        for key in keys {
            var req = URLRequest(url: usageURL)
            req.httpMethod = "GET"
            req.timeoutInterval = 15
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            let response = try await httpFetch(req)
            lastResponse = response
            if response.statusCode != 401 && response.statusCode != 403 {
                break
            }
        }

        guard let response = lastResponse else { return nil }
        if response.statusCode == 403 {
            // Valid Zen key without an OpenCode Go subscription.
            return nil
        }
        if response.statusCode == 401 {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn, ["driver": "opencode", "need": "model_provider"])
        }
        guard (200...299).contains(response.statusCode),
              let json = try? JSONValue.parse(response.data),
              let usage = json["usage"] else {
            throw UsageMapping.Failure.unavailable
        }

        var windows: [AccountInfo.UsageWindow] = []
        if let rolling = parseWindow(usage["rolling"], minutes: 5 * 60, scope: "rolling") {
            windows.append(rolling)
        }
        if let weekly = parseWindow(usage["weekly"], minutes: 7 * 24 * 60, scope: "weekly") {
            windows.append(weekly)
        }
        if let monthly = parseWindow(usage["monthly"], minutes: nil, kind: .monthly, scope: "monthly") {
            windows.append(monthly)
        }
        guard !windows.isEmpty else { throw UsageMapping.Failure.unavailable }

        return AccountInfo(
            kind: "opencode_go",
            plan: "go",
            usage: windows,
            layout: .horizonTracks,
            accent: .cobalt
        )
    }

    private static func parseWindow(
        _ entry: JSONValue?,
        minutes: Int?,
        kind: AccountInfo.UsageWindow.Kind? = nil,
        scope: String
    ) -> AccountInfo.UsageWindow? {
        guard let entry,
              let percent = UsageMapping.usedPercent(entry["percent"]),
              let resetsAt = UsageMapping.date(entry["resetsAt"]) else {
            return nil
        }
        return AccountInfo.UsageWindow(
            usedPercent: min(100, max(0, percent)),
            windowMinutes: minutes,
            resetsAt: resetsAt,
            scope: scope,
            kind: kind
        )
    }

    private static func readStoredKey(at dbURL: URL, integrationID: String) -> String? {
        var st = stat()
        guard lstat(dbURL.path, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == geteuid() else {
            return nil
        }
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 100)

        let sql = """
        SELECT value FROM credential
        WHERE integration_id = ? AND active IS NOT 0
        ORDER BY active DESC, time_created DESC, id DESC LIMIT 1
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, integrationID, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        guard sqlite3_step(stmt) == SQLITE_ROW, let cStr = sqlite3_column_text(stmt, 0) else {
            return nil
        }
        let raw = String(cString: cStr)
        guard let parsed = try? JSONValue.parse(Data(raw.utf8)),
              parsed["type"]?.string == "key",
              let key = parsed["key"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            return nil
        }
        if let server = parsed["metadata"]?["server"]?.string,
           let url = URL(string: server) {
            let normalized = "\(url.scheme ?? "")://\(url.host ?? "")\(url.path.hasSuffix("/") ? String(url.path.dropLast()) : url.path)"
            if normalized != "https://opencode.ai/console" {
                return nil
            }
        }
        return key
    }
}
