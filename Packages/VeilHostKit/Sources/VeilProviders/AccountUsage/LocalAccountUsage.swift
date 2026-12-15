import Darwin
import Foundation
import VeilEngine
import VeilProtocol
import VeilSystem

enum IsolatedStorage {
    static func verifiedHome(in environment: [String: String]) throws -> URL {
        guard let home = environment["HOME"], !home.isEmpty, home.hasPrefix("/") else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        let homeURL = URL(fileURLWithPath: home, isDirectory: true)
        // The HOME entry itself must be a directory even for callers without
        // an instance marker. lstat rejects a symlink without following it.
        var info = stat()
        guard !home.utf8.contains(0), lstat(homeURL.path, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        if environment["VEIL_AGENT_INSTANCE"] != nil {
            guard home != NSHomeDirectory() else {
                throw ProviderFailure(VPErrorCode.isolationFailed)
            }
            let resolvedHome = homeURL.resolvingSymlinksInPath().standardizedFileURL.path
            let standardizedHome = homeURL.standardizedFileURL.path
            guard resolvedHome == standardizedHome else {
                throw ProviderFailure(VPErrorCode.isolationFailed)
            }
        }
        return homeURL
    }

    static func verifiedDataHome(in env: [String: String]) throws -> (dataURL: URL, boundaryURL: URL, isolated: Bool) {
        let isolated = env["VEIL_AGENT_INSTANCE"] != nil
        let homeURL = try verifiedHome(in: env)
        let boundaryURL = isolated ? homeURL.deletingLastPathComponent() : homeURL
        if isolated {
            guard boundaryURL.resolvingSymlinksInPath().standardizedFileURL.path == boundaryURL.standardizedFileURL.path else {
                throw ProviderFailure(VPErrorCode.isolationFailed)
            }
        }
        let dataURL: URL
        if let xdg = env["XDG_DATA_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !xdg.isEmpty {
            dataURL = try resolvePath(xdg, inside: boundaryURL, isolated: isolated)
        } else {
            dataURL = homeURL.appendingPathComponent(".local/share", isDirectory: true)
            try verifyAncestors(dataURL, inside: boundaryURL, isolated: isolated)
        }
        return (dataURL, boundaryURL, isolated)
    }

    static func resolvePath(_ path: String, inside homeURL: URL, isolated: Bool) throws -> URL {
        guard path.hasPrefix("/") else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        let candidate = URL(fileURLWithPath: path).standardizedFileURL
        try verifyAncestors(candidate, inside: homeURL, isolated: isolated)
        return candidate
    }

    static func verifyAncestors(_ url: URL, inside homeURL: URL, isolated: Bool) throws {
        let homePath = homeURL.standardizedFileURL.path
        let targetPath = url.standardizedFileURL.path
        let homePrefix = homePath == "/" ? "/" : homePath + "/"
        let insideHome = targetPath == homePath || targetPath.hasPrefix(homePrefix)
        if isolated {
            guard insideHome else {
                throw ProviderFailure(VPErrorCode.isolationFailed)
            }
            let resolvedHome = homeURL.resolvingSymlinksInPath().standardizedFileURL.path
            let resolvedTarget = url.resolvingSymlinksInPath().standardizedFileURL.path
            let resolvedPrefix = resolvedHome == "/" ? "/" : resolvedHome + "/"
            guard resolvedTarget == resolvedHome || resolvedTarget.hasPrefix(resolvedPrefix) else {
                throw ProviderFailure(VPErrorCode.isolationFailed)
            }
        }
        guard insideHome, targetPath != homePath else { return }
        let relative = String(targetPath.dropFirst(homePrefix.count))
        let components = relative.split(separator: "/").map(String.init)
        var cursor = homePath
        for (idx, component) in components.enumerated() {
            cursor = (cursor as NSString).appendingPathComponent(component)
            var st = stat()
            if lstat(cursor, &st) == 0 {
                let kind = st.st_mode & S_IFMT
                guard kind != S_IFLNK, st.st_uid == geteuid() else {
                    throw ProviderFailure(VPErrorCode.isolationFailed)
                }
                if idx + 1 < components.count {
                    guard kind == S_IFDIR else {
                        throw ProviderFailure(VPErrorCode.isolationFailed)
                    }
                }
            } else if errno == ENOENT {
                break
            } else {
                throw ProviderFailure(VPErrorCode.isolationFailed)
            }
        }
    }

    static func readRegularFile(_ url: URL, maxBytes: Int = 512 << 10, requirePrivateMode: Bool = false,
                                minBytes: Int = 0) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(),
              info.st_nlink == 1,
              info.st_size >= off_t(minBytes),
              info.st_size <= off_t(maxBytes) else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        if requirePrivateMode && (info.st_mode & 0o077) != 0 {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = chunk.withUnsafeMutableBytes { buf in
                Darwin.read(fd, buf.baseAddress, buf.count)
            }
            if n < 0 {
                if errno == EINTR { continue }
                throw ProviderFailure(VPErrorCode.isolationFailed)
            }
            if n == 0 { break }
            if data.count + n > maxBytes {
                throw ProviderFailure(VPErrorCode.isolationFailed)
            }
            data.append(chunk, count: n)
        }
        guard data.count >= minBytes else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        return data
    }

    /// Reads up to `maxBytes` from the start of a regular, non-symlink file without size-limiting the whole file.
    static func readFileHeader(_ url: URL, maxBytes: Int) -> Data? {
        guard maxBytes > 0 else { return nil }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == geteuid(),
              info.st_nlink == 1 else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: maxBytes)
        var total = 0
        while total < maxBytes {
            let n = buffer.withUnsafeMutableBytes { buf in
                Darwin.read(fd, buf.baseAddress!.advanced(by: total), maxBytes - total)
            }
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            total += n
        }
        return total > 0 ? Data(buffer.prefix(total)) : nil
    }

    static func writePrivateFile(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        guard directory.resolvingSymlinksInPath().standardizedFileURL.path == directory.standardizedFileURL.path else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        var existing = stat()
        if lstat(url.path, &existing) == 0 {
            guard (existing.st_mode & S_IFMT) == S_IFREG, existing.st_uid == geteuid(), existing.st_nlink == 1 else {
                throw ProviderFailure(VPErrorCode.isolationFailed)
            }
        } else if errno != ENOENT {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }

        let tempURL = directory.appendingPathComponent(".\(url.lastPathComponent).tmp-\(UUID().uuidString)")
        let fd = open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        var committed = false
        defer {
            close(fd)
            if !committed { unlink(tempURL.path) }
        }
        let written = data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            var total = 0
            while total < raw.count {
                let n = Darwin.write(fd, base.advanced(by: total), raw.count - total)
                if n < 0 {
                    if errno == EINTR { continue }
                    return -1
                }
                if n == 0 { return -1 }
                total += n
            }
            return total
        }
        guard written == data.count, fchmod(fd, 0o600) == 0, fsync(fd) == 0,
              rename(tempURL.path, url.path) == 0 else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        committed = true
    }
}

// MARK: - Grok

enum GrokAccountUsage {
    private static let billingURL = URL(string: "https://cli-chat-proxy.grok.com/v1/billing?format=credits")!

    static func fetch(_ context: ProbeContext, cliFallback: ACPUsageCommand? = nil,
                      httpFetch: UsageHTTPFetch = UsageHTTP.live) async throws -> AccountInfo? {
        let homeURL = try IsolatedStorage.verifiedHome(in: context.environment)
        let isolated = context.environment["VEIL_AGENT_INSTANCE"] != nil
        let authURL = try resolveAuthURL(environment: context.environment, homeURL: homeURL, isolated: isolated)
        try IsolatedStorage.verifyAncestors(authURL, inside: homeURL, isolated: isolated)

        guard var token = try readOIDCToken(at: authURL) else {
            guard let cliFallback else { throw ProviderFailure(VPErrorCode.providerNotLoggedIn) }
            return try await ACPDriver.runUsageCommand(cliFallback, context: context)
        }

        var refreshedViaCLI = false
        if isExpiringSoon(token.expiresAt), let path = context.executablePath {
            refreshedViaCLI = true
            try await refreshViaCLI(executable: path, environment: context.environment)
            if let updated = try readOIDCToken(at: authURL) {
                token = updated
            }
        }

        var response = try await requestBilling(token: token.accessToken, httpFetch: httpFetch)
        if response.statusCode == 401 && !refreshedViaCLI, let path = context.executablePath {
            try await refreshViaCLI(executable: path, environment: context.environment)
            if let updated = try readOIDCToken(at: authURL), updated.accessToken != token.accessToken {
                token = updated
                response = try await requestBilling(token: updated.accessToken, httpFetch: httpFetch)
            }
        }
        if response.statusCode == 401 || response.statusCode == 403 {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
        }
        guard response.statusCode == 200 else {
            throw UsageMapping.Failure.unavailable
        }
        return try UsageMapping.grokBilling(
            JSONValue.parse(response.data),
            metadata: .init(
                email: token.email,
                username: token.username,
                userID: token.userID,
                tierPlan: token.tierPlan
            )
        )
    }

    private struct OIDCToken {
        var accessToken: String
        var expiresAt: Date?
        var email: String?
        var username: String?
        var userID: String?
        var tierPlan: String?
    }

    private static let jwtTierTable = [
        "free",
        "supergrok",
        "x_basic",
        "x_premium",
        "x_premium_plus",
        "supergrok_heavy",
        "supergrok_lite",
        "supergrok_plus",
        "zdr_team",
    ]

    private static func resolveAuthURL(environment: [String: String], homeURL: URL, isolated: Bool) throws -> URL {
        if let authPath = environment["GROK_AUTH_PATH"], !authPath.isEmpty {
            return try IsolatedStorage.resolvePath(authPath, inside: homeURL, isolated: isolated)
        }
        if let grokHome = environment["GROK_HOME"], !grokHome.isEmpty {
            let dir = try IsolatedStorage.resolvePath(grokHome, inside: homeURL, isolated: isolated)
            return dir.appendingPathComponent("auth.json")
        }
        return homeURL.appendingPathComponent(".grok/auth.json")
    }

    private static func readOIDCToken(at url: URL) throws -> OIDCToken? {
        guard let data = try IsolatedStorage.readRegularFile(url), !data.isEmpty,
              let root = try? JSONValue.parse(data), let entries = root.object else {
            return nil
        }
        let sorted = entries.sorted { lhs, rhs in
            score(key: lhs.key, value: lhs.value) > score(key: rhs.key, value: rhs.value)
        }
        for (_, value) in sorted {
            if let key = value["key"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty {
                let claims = JWTClaims.decodePayload(from: key)
                let tierPlan: String? = if let tierIndex = claims?["tier"]?.int,
                                           tierIndex >= 0,
                                           tierIndex < jwtTierTable.count {
                    jwtTierTable[Int(tierIndex)]
                } else {
                    nil
                }
                return OIDCToken(
                    accessToken: key,
                    expiresAt: UsageMapping.date(value["expires_at"]),
                    email: value["email"]?.string,
                    username: value["first_name"]?.string ?? value["name"]?.string,
                    userID: value["user_id"]?.string ?? value["principal_id"]?.string,
                    tierPlan: tierPlan
                )
            }
        }
        return nil
    }

    private static func score(key: String, value: JSONValue) -> Int {
        var total = 0
        if value["auth_mode"]?.string == "oidc" { total += 2 }
        if key.hasPrefix("https://auth.x.ai::") { total += 1 }
        return total
    }

    private static func isExpiringSoon(_ expiresAt: Date?) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt <= Date().addingTimeInterval(60)
    }

    private static func refreshViaCLI(executable: String, environment: [String: String]) async throws {
        let output = try await CommandRunner.run(executable, ["--no-auto-update", "models"],
                                                 environment: environment, timeout: .seconds(15), maxOutputBytes: 256 << 10)
        if !output.succeeded ||
            output.stdout.localizedCaseInsensitiveContains("not authenticated") ||
            output.stderr.localizedCaseInsensitiveContains("not authenticated") {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
        }
    }

    private static func requestBilling(token: String, httpFetch: UsageHTTPFetch) async throws -> (statusCode: Int, data: Data) {
        var request = URLRequest(url: billingURL)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("1.0.92", forHTTPHeaderField: "x-grok-client-version")
        request.setValue("cli", forHTTPHeaderField: "x-grok-client-mode")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await httpFetch(request)
    }
}

// MARK: - Kimi

private actor KimiRefreshCoordinator {
    private var inFlight: [String: Task<(accessToken: String, json: JSONValue), any Error>] = [:]

    func refresh(
        credURL: URL,
        staleAccessToken: String?,
        fallbackRefreshToken: String,
        fallbackJSON: JSONValue?,
        oauthHost: URL,
        headers: [String: String],
        httpFetch: @escaping UsageHTTPFetch
    ) async throws -> (accessToken: String, json: JSONValue) {
        let key = credURL.standardizedFileURL.path
        if let existing = inFlight[key] {
            return try await existing.value
        }
        let task = Task<(accessToken: String, json: JSONValue), any Error> {
            if let diskJSON = try KimiAccountUsage.readCredentialJSON(at: credURL),
               let diskAccess = diskJSON["access_token"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
               !diskAccess.isEmpty,
               diskAccess != staleAccessToken {
                let diskExpiresAt = UsageMapping.number(diskJSON["expires_at"])
                if diskExpiresAt == nil || diskExpiresAt! > Date().timeIntervalSince1970 + 60 {
                    return (diskAccess, diskJSON)
                }
            }
            let currentDisk = try KimiAccountUsage.readCredentialJSON(at: credURL) ?? fallbackJSON
            let rt = currentDisk?["refresh_token"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
            let tokenToUse = (rt?.isEmpty == false ? rt : nil) ?? fallbackRefreshToken
            let refreshed = try await KimiAccountUsage.refreshAccessToken(
                oauthHost: oauthHost,
                refreshToken: tokenToUse,
                existing: currentDisk,
                headers: headers,
                httpFetch: httpFetch
            )
            try IsolatedStorage.writePrivateFile(try refreshed.json.serialized(), to: credURL)
            return refreshed
        }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        return try await task.value
    }
}

enum KimiAccountUsage {
    private static let refreshCoordinator = KimiRefreshCoordinator()
    private static let clientID = "17e5f671-d194-4dfb-9706-5516cb48c098"
    private static let defaultMainlandBaseURL = "https://api.kimi.com/coding/v1"
    private static let defaultGlobalBaseURL = "https://api.kimi.ai/coding/v1"
    private static let defaultOAuthHost = "https://auth.kimi.com"

    struct Config {
        var baseURL: String?
        var apiKey: String?
        var oauthKey: String?
        var oauthHost: String?
    }

    static func fetch(_ context: ProbeContext, httpFetch: @escaping UsageHTTPFetch = UsageHTTP.live) async throws -> AccountInfo? {
        let homeURL = try IsolatedStorage.verifiedHome(in: context.environment)
        let isolated = context.environment["VEIL_AGENT_INSTANCE"] != nil
        let kimiHome: URL
        if let override = context.environment["KIMI_CODE_HOME"], !override.isEmpty {
            kimiHome = try IsolatedStorage.resolvePath(override, inside: homeURL, isolated: isolated)
        } else {
            kimiHome = homeURL.appendingPathComponent(".kimi-code", isDirectory: true)
        }

        let configURL = kimiHome.appendingPathComponent("config.toml")
        try IsolatedStorage.verifyAncestors(configURL, inside: homeURL, isolated: isolated)
        let config = try readConfig(at: configURL)
        let baseURL = try resolveBaseURL(environment: context.environment, config: config, kimiHome: kimiHome, homeURL: homeURL, isolated: isolated)
        let oauthHost = try resolveOAuthHost(environment: context.environment, config: config)
        let credURL = try resolveCredentialURL(oauthKey: config.oauthKey ?? "oauth/kimi-code", kimiHome: kimiHome)
        try IsolatedStorage.verifyAncestors(credURL, inside: homeURL, isolated: isolated)
        let deviceURL = kimiHome.appendingPathComponent("device_id")
        try IsolatedStorage.verifyAncestors(deviceURL, inside: homeURL, isolated: isolated)
        let deviceID = try readDeviceID(at: deviceURL)
        let headers = defaultHeaders(deviceID: deviceID)

        var credJSON = try readCredentialJSON(at: credURL)
        var accessToken = credJSON?["access_token"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let refreshToken = credJSON?["refresh_token"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines)
        let expiresAt = UsageMapping.number(credJSON?["expires_at"])

        let apiKeyFallback = config.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        if (accessToken == nil || accessToken?.isEmpty == true) && (refreshToken == nil || refreshToken?.isEmpty == true) {
            guard let apiKeyFallback, !apiKeyFallback.isEmpty else {
                throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
            }
            accessToken = apiKeyFallback
        }

        var refreshedThisCall = false
        let needsPreemptiveRefresh = refreshToken?.isEmpty == false &&
            (accessToken?.isEmpty != false || (expiresAt != nil && (!expiresAt!.isFinite || expiresAt! <= Date().timeIntervalSince1970 + 60)))
        if needsPreemptiveRefresh, let rt = refreshToken {
            refreshedThisCall = true
            let refreshed = try await refreshCoordinator.refresh(
                credURL: credURL,
                staleAccessToken: accessToken,
                fallbackRefreshToken: rt,
                fallbackJSON: credJSON,
                oauthHost: oauthHost,
                headers: headers,
                httpFetch: httpFetch
            )
            credJSON = refreshed.json
            accessToken = refreshed.accessToken
        }

        guard var bearer = accessToken, !bearer.isEmpty else {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
        }

        var response = try await requestUsage(baseURL: baseURL, accessToken: bearer, headers: headers, httpFetch: httpFetch)
        if response.statusCode == 401 && !refreshedThisCall, let rt = refreshToken, !rt.isEmpty {
            let refreshed = try await refreshCoordinator.refresh(
                credURL: credURL,
                staleAccessToken: bearer,
                fallbackRefreshToken: rt,
                fallbackJSON: credJSON,
                oauthHost: oauthHost,
                headers: headers,
                httpFetch: httpFetch
            )
            credJSON = refreshed.json
            bearer = refreshed.accessToken
            response = try await requestUsage(baseURL: baseURL, accessToken: bearer, headers: headers, httpFetch: httpFetch)
        }

        if response.statusCode == 401 || response.statusCode == 403 {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
        }
        guard response.statusCode == 200 else {
            throw UsageMapping.Failure.unavailable
        }
        var profileJSON: JSONValue?
        if let profileReply = try? await requestProfile(baseURL: baseURL, accessToken: bearer, headers: headers, httpFetch: httpFetch),
           profileReply.statusCode == 200 {
            profileJSON = try? JSONValue.parse(profileReply.data)
        }
        return try UsageMapping.kimi(JSONValue.parse(response.data), profile: profileJSON)
    }

    static func parseConfigTOML(_ text: String) -> Config {
        var result = Config()
        enum Section { case other, provider, oauth }
        var section: Section = .other

        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = stripTOMLComment(String(rawLine)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                let name = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                let normalized = name.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "'", with: "")
                if normalized == "providers.managed:kimi-code" {
                    section = .provider
                } else if normalized == "providers.managed:kimi-code.oauth" {
                    section = .oauth
                } else {
                    section = .other
                }
                continue
            }
            guard section != .other, let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\"", with: "")
                .replacingOccurrences(of: "'", with: "")
            let valueRaw = line[line.index(after: eq)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard let value = unquoteTOMLString(valueRaw) else { continue }
            switch (section, key) {
            case (.provider, "base_url"): result.baseURL = value
            case (.provider, "api_key"): result.apiKey = value
            case (.oauth, "key"): result.oauthKey = value
            case (.oauth, "oauth_host"): result.oauthHost = value
            default: break
            }
        }
        return result
    }

    private static func stripTOMLComment(_ line: String) -> String {
        var inDouble = false
        var inSingle = false
        var escaped = false
        for idx in line.indices {
            let ch = line[idx]
            if escaped {
                escaped = false
                continue
            }
            if ch == "\\" && inDouble {
                escaped = true
                continue
            }
            if ch == "\"" && !inSingle { inDouble.toggle() }
            else if ch == "'" && !inDouble { inSingle.toggle() }
            else if ch == "#" && !inDouble && !inSingle {
                return String(line[..<idx])
            }
        }
        return line
    }

    private static func unquoteTOMLString(_ raw: String) -> String? {
        if raw.hasPrefix("\"") && raw.hasSuffix("\"") && raw.count >= 2 {
            return String(raw.dropFirst().dropLast())
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        if raw.hasPrefix("'") && raw.hasSuffix("'") && raw.count >= 2 {
            return String(raw.dropFirst().dropLast())
        }
        return nil
    }

    private static func readConfig(at url: URL) throws -> Config {
        guard let data = try IsolatedStorage.readRegularFile(url),
              let text = String(data: data, encoding: .utf8) else {
            return Config()
        }
        return parseConfigTOML(text)
    }

    static func resolveBaseURL(environment: [String: String], config: Config, kimiHome: URL,
                               homeURL: URL? = nil, isolated: Bool = false) throws -> URL {
        if let envURL = environment["KIMI_CODE_BASE_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines), !envURL.isEmpty {
            let trimmed = envURL.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
            guard let url = URL(string: trimmed), url.scheme?.lowercased() == "https",
                  let host = url.host?.lowercased(), host == "api.kimi.com" || host == "api.kimi.ai" else {
                throw UsageMapping.Failure.unavailable
            }
            return url
        }
        if let cfgURL = config.baseURL?.trimmingCharacters(in: .whitespacesAndNewlines), !cfgURL.isEmpty {
            let trimmed = cfgURL.replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
            if let url = URL(string: trimmed), url.scheme?.lowercased() == "https",
               let host = url.host?.lowercased(), host == "api.kimi.com" || host == "api.kimi.ai" {
                return url
            }
        }
        let regionURL = kimiHome.appendingPathComponent("region.json")
        if let homeURL { try IsolatedStorage.verifyAncestors(regionURL, inside: homeURL, isolated: isolated) }
        if let data = try IsolatedStorage.readRegularFile(regionURL),
           let json = try? JSONValue.parse(data),
           json["region"]?.string?.lowercased() == "global" {
            return URL(string: defaultGlobalBaseURL)!
        }
        return URL(string: defaultMainlandBaseURL)!
    }

    static func resolveOAuthHost(environment: [String: String], config: Config) throws -> URL {
        let raw = (environment["KIMI_CODE_OAUTH_HOST"] ?? environment["KIMI_OAUTH_HOST"] ?? config.oauthHost ?? defaultOAuthHost)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/+$", with: "", options: .regularExpression)
        guard let url = URL(string: raw), url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "auth.kimi.com" else {
            throw UsageMapping.Failure.unavailable
        }
        return url
    }

    static func resolveCredentialURL(oauthKey: String, kimiHome: URL) throws -> URL {
        let stripped = oauthKey.hasPrefix("oauth/") ? String(oauthKey.dropFirst("oauth/".count)) : oauthKey
        guard !stripped.isEmpty, stripped != ".", stripped != "..",
              stripped.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else {
            throw ProviderFailure(VPErrorCode.isolationFailed)
        }
        return kimiHome.appendingPathComponent("credentials", isDirectory: true).appendingPathComponent("\(stripped).json")
    }

    fileprivate static func readCredentialJSON(at url: URL) throws -> JSONValue? {
        guard let data = try IsolatedStorage.readRegularFile(url), !data.isEmpty else { return nil }
        return try? JSONValue.parse(data)
    }

    private static func readDeviceID(at url: URL) throws -> String? {
        guard let data = try IsolatedStorage.readRegularFile(url, maxBytes: 256),
              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return asciiHeader(text, fallback: "")
    }

    private static func asciiHeader(_ text: String, fallback: String = "unknown") -> String {
        let scalars = text.unicodeScalars.filter { $0.value >= 0x20 && $0.value <= 0x7E }
        let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? fallback : cleaned
    }

    private static func defaultHeaders(deviceID: String?) -> [String: String] {
        let osVersion = asciiHeader(ProcessInfo.processInfo.operatingSystemVersionString)
        let hostName = asciiHeader(ProcessInfo.processInfo.hostName)
        var headers = [
            "User-Agent": "kimi-code-cli/2.9.1",
            "X-Msh-Platform": "kimi_code_cli",
            "X-Msh-Version": "2.9.1",
            "X-Msh-Device-Name": hostName,
            "X-Msh-Device-Model": "macOS \(osVersion) arm64",
            "X-Msh-Os-Version": osVersion,
        ]
        if let deviceID, !deviceID.isEmpty {
            headers["X-Msh-Device-Id"] = deviceID
        }
        return headers
    }

    fileprivate static func refreshAccessToken(oauthHost: URL, refreshToken: String, existing: JSONValue?,
                                               headers: [String: String],
                                               httpFetch: UsageHTTPFetch) async throws -> (accessToken: String, json: JSONValue) {
        let tokenURL = oauthHost.appendingPathComponent("api/oauth/token")
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }

        let form = [
            "client_id": clientID,
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
        ]
            .sorted { $0.key < $1.key }
            .map { "\(formEncode($0.key))=\(formEncode($0.value))" }
            .joined(separator: "&")
        request.httpBody = Data(form.utf8)

        let (status, data) = try await httpFetch(request)
        let payload = try? JSONValue.parse(data)
        if status == 401 || status == 403 || payload?["error"]?.string == "invalid_grant" {
            throw ProviderFailure(VPErrorCode.providerNotLoggedIn)
        }
        guard status == 200,
              let payload,
              let newAccess = payload["access_token"]?.string, !newAccess.isEmpty,
              let expiresIn = UsageMapping.number(payload["expires_in"]),
              expiresIn.isFinite, expiresIn > 0, expiresIn <= Double(Int64.max / 2) else {
            throw UsageMapping.Failure.unavailable
        }
        let newRefresh = payload["refresh_token"]?.string.flatMap { $0.isEmpty ? nil : $0 } ?? refreshToken
        var updated = existing?.object ?? [:]
        updated["access_token"] = .string(newAccess)
        updated["refresh_token"] = .string(newRefresh)
        let expiresSeconds = Int64(expiresIn.rounded(.down))
        updated["expires_in"] = .int(expiresSeconds)
        let nowSeconds = Int64(Date().timeIntervalSince1970)
        updated["expires_at"] = .int(nowSeconds &+ expiresSeconds)
        updated["scope"] = .string(payload["scope"]?.string ?? updated["scope"]?.string ?? "")
        updated["token_type"] = .string(payload["token_type"]?.string ?? updated["token_type"]?.string ?? "Bearer")
        return (newAccess, .object(updated))
    }

    private static func formEncode(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func requestUsage(baseURL: URL, accessToken: String, headers: [String: String],
                                     httpFetch: UsageHTTPFetch) async throws -> (statusCode: Int, data: Data) {
        var request = URLRequest(url: baseURL.appendingPathComponent("usages"))
        request.httpMethod = "GET"
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await httpFetch(request)
    }

    private static func requestProfile(baseURL: URL, accessToken: String, headers: [String: String],
                                       httpFetch: UsageHTTPFetch) async throws -> (statusCode: Int, data: Data) {
        var request = URLRequest(url: baseURL.appendingPathComponent("me"))
        request.httpMethod = "GET"
        request.timeoutInterval = 8
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return try await httpFetch(request)
    }
}
