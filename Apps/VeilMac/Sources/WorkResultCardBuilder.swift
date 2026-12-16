import Foundation
import VeilProtocol
import VeilUI

// MARK: - Models

enum WorkResultCard: Identifiable, Sendable {
    case generatedImage(itemID: String, url: URL)
    case fileChange(FileChangeCardModel)
    case testRun(TestRunCardModel)
    case localService(LocalServiceCardModel)

    var id: String {
        switch self {
        case .generatedImage(let itemID, _): return "image-\(itemID)"
        case .fileChange(let model): return "fc-\(model.id)"
        case .testRun(let model): return "tr-\(model.id)"
        case .localService(let model): return "ls-\(model.id)"
        }
    }

    var hasFailure: Bool {
        switch self {
        case .generatedImage: return false
        case .fileChange(let model): return model.hasFailure
        case .testRun(let model): return model.hasFailure
        case .localService(let model): return model.hasFailure
        }
    }
}

enum CardRunState: Sendable {
    case passed
    case running
    case failed
}

struct FileChangeEntry: Identifiable, Sendable {
    let id: String
    let path: String
    let additions: UInt32
    let deletions: UInt32
    let isDeleted: Bool
    let isSensitive: Bool
}

struct FileChangeCardModel: Identifiable, Sendable {
    let id: Int
    let entries: [FileChangeEntry]
    let totalAdditions: UInt64
    let totalDeletions: UInt64
    let hasFailure: Bool
    let hasWarning: Bool
}

struct TestRunEntry: Identifiable, Sendable {
    let id: Int
    let runner: String
    let state: CardRunState
    let passedCount: Int?
    let failedCount: Int?
    let summaryLine: String?
    let firstFailureLine: String?
    let exitCode: Int32?
}

struct TestRunCardModel: Identifiable, Sendable {
    let id: Int
    let header: String
    let state: CardRunState
    let entries: [TestRunEntry]

    var hasFailure: Bool { state == .failed }
}

struct LocalServiceEntry: Identifiable, Sendable {
    let id: Int
    let techName: String
    let rootURL: URL
    let displayOrigin: String
    let state: CardRunState
    let httpStatus: Int?
    let isVerifiedReady: Bool
    let safeSummary: String?
}

struct LocalServiceCardModel: Identifiable, Sendable {
    let id: Int
    let header: String
    let state: CardRunState
    let entries: [LocalServiceEntry]

    var hasFailure: Bool { state == .failed }
}

// MARK: - Builder & Parsers

enum WorkResultCardBuilder {
    static func build(from items: [VPItem]) -> [WorkResultCard] {
        var rawCards: [WorkResultCard] = []

        var pendingFileEntries: [FileChangeEntry] = []
        var pendingFileFailed = false
        var pendingTests: [TestRunEntry] = []
        var pendingServices: [LocalServiceEntry] = []
        var nextID = 0

        func flushFiles() {
            guard !pendingFileEntries.isEmpty else { return }
            let merged = mergeFileEntries(pendingFileEntries)
            let totalAdd = merged.reduce(UInt64(0)) { $0 + UInt64($1.additions) }
            let totalDel = merged.reduce(UInt64(0)) { $0 + UInt64($1.deletions) }
            let hasWarn = merged.contains { $0.isDeleted || $0.isSensitive }
            rawCards.append(
                .fileChange(
                    FileChangeCardModel(
                        id: nextID,
                        entries: merged,
                        totalAdditions: totalAdd,
                        totalDeletions: totalDel,
                        hasFailure: pendingFileFailed,
                        hasWarning: hasWarn
                    )
                )
            )
            nextID += 1
            pendingFileEntries = []
            pendingFileFailed = false
        }

        func flushTests() {
            guard !pendingTests.isEmpty else { return }
            let ordered = pendingTests.sorted { lhs, rhs in
                statePriority(lhs.state) < statePriority(rhs.state)
            }
            let overallState = aggregateState(ordered.map(\.state))
            let runners = Array(NSOrderedSet(array: ordered.map(\.runner))) as? [String] ?? []
            let header = runners.count == 1 ? runners[0] : runners.prefix(2).joined(separator: " / ")
            rawCards.append(
                .testRun(
                    TestRunCardModel(
                        id: nextID,
                        header: header.isEmpty ? "test" : header,
                        state: overallState,
                        entries: ordered
                    )
                )
            )
            nextID += 1
            pendingTests = []
        }

        func flushServices() {
            guard !pendingServices.isEmpty else { return }
            let deduped = mergeServiceEntries(pendingServices)
            let ordered = deduped.sorted { lhs, rhs in
                statePriority(lhs.state) < statePriority(rhs.state)
            }
            let overallState = aggregateState(ordered.map(\.state))
            let header = "localhost"
            rawCards.append(
                .localService(
                    LocalServiceCardModel(
                        id: nextID,
                        header: header,
                        state: overallState,
                        entries: ordered
                    )
                )
            )
            nextID += 1
            pendingServices = []
        }

        for (index, item) in items.enumerated() {
            if item.kind == .fileChange {
                flushTests()
                flushServices()
                if item.status == .failed {
                    pendingFileFailed = true
                }
                for fc in item.fileChanges {
                    let path = fc.path.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !path.isEmpty else { continue }
                    let isDel = fc.kind == .delete
                    let isSens = isSensitivePath(path)
                    pendingFileEntries.append(
                        FileChangeEntry(
                            id: path,
                            path: path,
                            additions: fc.additions,
                            deletions: fc.deletions,
                            isDeleted: isDel,
                            isSensitive: isSens
                        )
                    )
                }
            } else if item.kind == .command {
                flushFiles()
                if let testEntry = parseTestCommand(item: item, id: index) {
                    flushServices()
                    pendingTests.append(testEntry)
                } else if let serviceEntry = parseLocalServiceCommand(item: item, id: index) {
                    flushTests()
                    pendingServices.append(serviceEntry)
                } else {
                    flushTests()
                    flushServices()
                }
            } else {
                flushFiles()
                flushTests()
                flushServices()
                if let url = ToolCallPresentation.generatedImageURL(for: item) {
                    rawCards.append(.generatedImage(itemID: item.id, url: url))
                }
            }
        }

        flushFiles()
        flushTests()
        flushServices()

        let failedCards = rawCards.filter(\.hasFailure)
        let otherCards = rawCards.filter { !$0.hasFailure }
        return failedCards + otherCards
    }

    private static func statePriority(_ state: CardRunState) -> Int {
        switch state {
        case .failed: return 0
        case .running: return 1
        case .passed: return 2
        }
    }

    private static func aggregateState(_ states: [CardRunState]) -> CardRunState {
        if states.contains(.failed) { return .failed }
        if states.contains(.running) { return .running }
        return .passed
    }

    private static func mergeFileEntries(_ entries: [FileChangeEntry]) -> [FileChangeEntry] {
        var order: [String] = []
        var map: [String: FileChangeEntry] = [:]

        for entry in entries {
            if let existing = map[entry.path] {
                let add = existing.additions &+ entry.additions
                let del = existing.deletions &+ entry.deletions
                map[entry.path] = FileChangeEntry(
                    id: entry.path,
                    path: entry.path,
                    additions: add,
                    deletions: del,
                    isDeleted: entry.isDeleted,
                    isSensitive: existing.isSensitive || entry.isSensitive
                )
            } else {
                order.append(entry.path)
                map[entry.path] = entry
            }
        }

        let merged = order.compactMap { map[$0] }
        let warnings = merged.filter { $0.isSensitive || $0.isDeleted }
        let normals = merged.filter { !$0.isSensitive && !$0.isDeleted }
        return warnings + normals
    }

    private static func mergeServiceEntries(_ entries: [LocalServiceEntry]) -> [LocalServiceEntry] {
        var order: [String] = []
        var map: [String: LocalServiceEntry] = [:]

        for entry in entries {
            let key = entry.displayOrigin
            if map[key] != nil {
                let verified = entry.isVerifiedReady
                let status = entry.httpStatus
                let summary = entry.safeSummary
                map[key] = LocalServiceEntry(
                    id: entry.id,
                    techName: entry.techName,
                    rootURL: entry.rootURL,
                    displayOrigin: key,
                    state: entry.state,
                    httpStatus: status,
                    isVerifiedReady: verified,
                    safeSummary: summary
                )
            } else {
                order.append(key)
                map[key] = entry
            }
        }

        return order.compactMap { map[$0] }
    }

    // MARK: Sensitive Path Detection

    private static func isSensitivePath(_ path: String) -> Bool {
        let lower = path.lowercased()
        let fileName = (lower as NSString).lastPathComponent
        let exactMatches: Set<String> = [
            ".env", ".npmrc", ".netrc", ".pypirc", "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa",
            "master.key",
            "google-services.json", "serviceaccount.json"
        ]
        if exactMatches.contains(fileName) { return true }
        if fileName.hasPrefix(".env.") { return true }

        let sensitiveExts = [".pem", ".key", ".p12", ".pfx", ".jks", ".keystore", ".mobileprovision"]
        if sensitiveExts.contains(where: { fileName.hasSuffix($0) }) { return true }

        let sensitiveTokens = ["secret", "credential", "private_key", "privatekey", "token"]
        if sensitiveTokens.contains(where: { fileName.contains($0) }) { return true }

        return false
    }

    // MARK: Test Command Parsing

    private static func parseTestCommand(item: VPItem, id: Int) -> TestRunEntry? {
        let cmd = item.command.command
        let summary = item.command.outputSummary
        guard let runner = detectTestRunner(command: cmd) else { return nil }

        let state = commandState(item: item)
        let counts = extractTestCounts(from: summary)
        let summaryLine = extractTestSummaryLine(from: summary)
        let firstFailure = state == .failed ? extractFirstFailureLine(from: summary) : nil
        let exitCode: Int32? = item.command.hasExitCode ? item.command.exitCode : nil

        return TestRunEntry(
            id: id,
            runner: runner,
            state: state,
            passedCount: counts.passed,
            failedCount: counts.failed,
            summaryLine: summaryLine.map(sanitizeLine),
            firstFailureLine: firstFailure.map(sanitizeLine),
            exitCode: exitCode
        )
    }

    private static func detectTestRunner(command: String) -> String? {
        let segments = command
            .replacingOccurrences(of: "&&", with: "\n")
            .replacingOccurrences(of: "||", with: "\n")
            .replacingOccurrences(of: ";", with: "\n")
            .replacingOccurrences(of: "|", with: "\n")
            .components(separatedBy: .newlines)

        for segment in segments {
            var tokens = segment
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: .whitespaces)
                .filter { !$0.isEmpty }
                .map { $0.lowercased() }

            while let first = tokens.first {
                if first.contains("=") && !first.hasPrefix("-") && !first.hasPrefix("/") {
                    tokens.removeFirst()
                } else if ["env", "time", "nice", "nohup", "npx", "exec"].contains(first) {
                    tokens.removeFirst()
                } else if (first == "uv" || first == "poetry") && tokens.count >= 2 && tokens[1] == "run" {
                    tokens.removeFirst(2)
                } else if first == "bundle" && tokens.count >= 2 && tokens[1] == "exec" {
                    tokens.removeFirst(2)
                } else if (first == "python" || first == "python3" || first.hasSuffix("/python") || first.hasSuffix("/python3"))
                    && tokens.count >= 2 && tokens[1] == "-m" {
                    tokens.removeFirst(2)
                } else {
                    break
                }
            }

            guard let headRaw = tokens.first else { continue }
            let head = (headRaw as NSString).lastPathComponent
            let second = tokens.count >= 2 ? tokens[1] : nil
            let third = tokens.count >= 3 ? tokens[2] : nil

            switch head {
            case "pytest", "py.test": return "pytest"
            case "vitest": return "vitest"
            case "jest": return "jest"
            case "unittest": return "unittest"
            case "rspec": return "rspec"
            case "swift" where second == "test": return "swift test"
            case "npm" where second == "test" || (second == "run" && third == "test"): return "npm test"
            case "pnpm" where second == "test" || (second == "run" && third == "test"): return "pnpm test"
            case "yarn" where second == "test": return "yarn test"
            case "bun" where second == "test": return "bun test"
            case "go" where second == "test": return "go test"
            case "cargo" where second == "test": return "cargo test"
            case "xcodebuild" where tokens.contains("test"): return "xcodebuild test"
            case "mvn" where second == "test": return "mvn test"
            case "gradle" where second == "test", "gradlew" where second == "test": return "gradle test"
            default: continue
            }
        }
        return nil
    }

    private static func matchesCommandToken(_ text: String, needle: String) -> Bool {
        guard let range = text.range(of: needle) else { return false }
        let beforeOK: Bool = {
            if range.lowerBound == text.startIndex { return true }
            let ch = text[text.index(before: range.lowerBound)]
            return ch.isWhitespace || ch == "/" || ch == ";" || ch == "&" || ch == "|"
        }()
        let afterOK: Bool = {
            if range.upperBound == text.endIndex { return true }
            let ch = text[range.upperBound]
            return ch.isWhitespace || ch == ";" || ch == "&" || ch == "|" || ch == "\n"
        }()
        return beforeOK && afterOK
    }

    private static func commandState(item: VPItem) -> CardRunState {
        if item.status != .completed && item.status != .inProgress { return .failed }
        if item.command.hasExitCode && item.command.exitCode != 0 { return .failed }
        if item.status == .inProgress { return .running }
        return .passed
    }

    private static func extractTestCounts(from output: String) -> (passed: Int?, failed: Int?) {
        let lower = output.lowercased()
        var passed: Int?
        var failed: Int?

        let passPatterns = [
            #"(\d+)\s+passed"#,
            #"passed[:\s]+(\d+)"#,
            #"executed\s+(\d+)\s+tests?,\s+with\s+0\s+failures?"#,
            #"ok\s+\S+\s+\d"#,
            #"tests?[:\s]+(\d+)\s+passed"#
        ]
        for pattern in passPatterns {
            if let val = firstCaptureInt(pattern: pattern, in: lower) {
                passed = val
                break
            }
        }

        let failPatterns = [
            #"(\d+)\s+failed"#,
            #"failed[:\s]+(\d+)"#,
            #"with\s+(\d+)\s+failures?"#,
            #"(\d+)\s+errors?"#
        ]
        for pattern in failPatterns {
            if let val = firstCaptureInt(pattern: pattern, in: lower) {
                failed = val
                break
            }
        }

        return (passed, failed)
    }

    private static func extractTestSummaryLine(from output: String) -> String? {
        let lines = output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let keywords = ["passed", "failed", "executed", "test suites", "tests:", "ok ", "fail ", "error:"]
        for line in lines.reversed() {
            let lower = line.lowercased()
            if keywords.contains(where: { lower.contains($0) }) {
                return line
            }
        }
        return lines.last
    }

    private static func extractFirstFailureLine(from output: String) -> String? {
        let lines = output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for line in lines {
            if let pytestFailure = extractPytestFailureSummary(from: line) {
                return pytestFailure
            }
        }

        let prefixes = ["failed ", "fail ", "--- fail:", "error:", "assertionerror", "xctassert", "● ", "× "]
        for line in lines {
            let lower = line.lowercased()
            if prefixes.contains(where: { lower.hasPrefix($0) || lower.contains($0) }) {
                return line
            }
        }
        return nil
    }

    private static func extractPytestFailureSummary(from line: String) -> String? {
        guard line.lowercased().hasPrefix("failed ") else { return nil }
        let body = String(line.dropFirst("failed ".count)).trimmingCharacters(in: .whitespaces)
        guard body.contains("::") else { return nil }

        let nodePart: String
        let reasonPart: String?
        if let sepRange = body.range(of: " - ") {
            nodePart = String(body[..<sepRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let reason = String(body[sepRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            reasonPart = reason.isEmpty || reason.hasSuffix("...") || reason.hasSuffix("…") ? nil : reason
        } else {
            nodePart = body
            reasonPart = nil
        }

        guard let lastDoubleColon = nodePart.range(of: "::", options: .backwards) else { return nil }
        let testName = String(nodePart[lastDoubleColon.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !testName.isEmpty else { return nil }

        if let reasonPart {
            return "\(testName) - \(reasonPart)"
        }
        return testName
    }

    // MARK: Local Service Parsing

    private static func parseLocalServiceCommand(item: VPItem, id: Int) -> LocalServiceEntry? {
        let cmd = item.command.command
        let summary = item.command.outputSummary
        let isCurlHead = isCurlHeadCommand(cmd)
        let serviceTech = detectServiceStartCommand(cmd)

        guard isCurlHead || serviceTech != nil else { return nil }

        let combined = isCurlHead ? cmd : summary
        guard let validated = extractValidatedLocalRootURL(from: combined) else { return nil }

        var state = commandState(item: item)
        let httpStatus = isCurlHead ? extractHTTPStatus(from: summary) : nil
        if let httpStatus, httpStatus >= 400 { state = .failed }
        let explicitReady = !isCurlHead && state == .running && hasExplicitReadySignal(in: summary)
        let verifiedReady = explicitReady

        let techName = isCurlHead ? "curl -I" : (serviceTech ?? "HTTP")
        let safeSummary: String?
        if let code = httpStatus {
            safeSummary = "HTTP \(code)"
        } else {
            safeSummary = extractSafeServiceLine(from: summary).map(sanitizeLine)
        }

        return LocalServiceEntry(
            id: id,
            techName: techName,
            rootURL: validated.url,
            displayOrigin: validated.origin,
            state: state,
            httpStatus: httpStatus,
            isVerifiedReady: verifiedReady,
            safeSummary: safeSummary
        )
    }

    private static func isCurlHeadCommand(_ command: String) -> Bool {
        command.range(of: #"^\s*(?:/[^\s]+/)?curl\s+(?:-[sfSL]*I[sfSL]*|--head)\s+["']?http://(?:localhost|127\.0\.0\.1):[0-9]{1,5}/?["']?\s*$"#, options: .regularExpression) != nil
    }

    private static func detectServiceStartCommand(_ command: String) -> String? {
        let lower = command.lowercased()
        let runners: [(String, String)] = [
            ("uvicorn", "uvicorn"),
            ("gunicorn", "gunicorn"),
            ("flask run", "flask"),
            ("next dev", "next"),
            ("vite", "vite"),
            ("npm run dev", "npm dev"),
            ("pnpm dev", "pnpm dev"),
            ("pnpm run dev", "pnpm dev"),
            ("yarn dev", "yarn dev"),
            ("bun dev", "bun dev"),
            ("bun run dev", "bun dev"),
            ("http.server", "http.server"),
            ("hugo server", "hugo"),
            ("rails server", "rails"),
            ("rails s", "rails"),
            ("manage.py runserver", "django"),
            ("php -s", "php"),
            ("http-server", "http-server"),
            ("astro dev", "astro"),
            ("nuxt dev", "nuxt"),
            ("deno serve", "deno"),
            ("webpack serve", "webpack")
        ]
        for (needle, label) in runners {
            if matchesCommandToken(lower, needle: needle) {
                return label
            }
        }
        return nil
    }

    private static func extractValidatedLocalRootURL(from text: String) -> (url: URL, origin: String)? {
        let pattern = #"http://(?:localhost|127\.0\.0\.1):(\d{1,5})(?:[^\s"'`<>)}\]]*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))

        for match in matches {
            let rawCandidate = nsText.substring(with: match.range)
                .trimmingCharacters(in: CharacterSet(charactersIn: ".,;:)"))

            guard let validated = validateStrictLocalRootURL(rawCandidate) else {
                continue
            }
            return validated
        }
        return nil
    }

    private static func validateStrictLocalRootURL(_ raw: String) -> (url: URL, origin: String)? {
        if raw.contains("@") || raw.contains("?") || raw.contains("#") || raw.contains("\\") {
            return nil
        }
        if raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return nil
        }

        guard let components = URLComponents(string: raw) else { return nil }
        guard components.scheme?.lowercased() == "http" else { return nil }
        guard components.user == nil, components.password == nil else { return nil }
        guard components.query == nil, components.fragment == nil else { return nil }
        guard components.path.isEmpty || components.path == "/" else { return nil }

        guard let host = components.host?.lowercased(),
              host == "localhost" || host == "127.0.0.1"
        else { return nil }

        guard let port = components.port, (1...65535).contains(port) else { return nil }

        let origin = "http://\(host):\(port)"
        guard let canonicalURL = URL(string: origin) else { return nil }
        return (canonicalURL, origin)
    }

    private static func extractHTTPStatus(from output: String) -> Int? {
        let pattern = #"HTTP/\d(?:\.\d)?\s+(\d{3})"#
        return firstCaptureInt(pattern: pattern, in: output)
    }

    private static func hasExplicitReadySignal(in output: String) -> Bool {
        let lower = output.lowercased()
        let signals = [
            "listening on",
            "ready in",
            "started server",
            "uvicorn running on",
            "running on http://",
            "serving http on",
            "accepting connections",
            "local:   http://",
            "local: http://"
        ]
        return signals.contains { lower.contains($0) }
    }

    private static func extractSafeServiceLine(from output: String) -> String? {
        let lines = output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        for line in lines {
            let lower = line.lowercased()
            if lower.contains("localhost:") || lower.contains("127.0.0.1:") || lower.hasPrefix("http/") {
                return line
            }
        }
        return nil
    }

    // MARK: Sanitization & Regex Helpers

    private static func sanitizeLine(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let redactionPatterns = [
            #"(?i)(token|password|passwd|secret|api[_-]?key|authorization)\s*[=:]\s*\S+"#,
            #"(?i)bearer\s+[A-Za-z0-9\-._~+/]+=*"#,
            #"--(?:token|password|secret|key)\s+\S+"#
        ]
        for pattern in redactionPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(location: 0, length: (text as NSString).length)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "***")
            }
        }
        if text.count > 120 {
            let idx = text.index(text.startIndex, offsetBy: 120)
            return String(text[..<idx]) + "…"
        }
        return text
    }

    private static func firstCaptureInt(pattern: String, in text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsText = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: nsText.length)),
              match.numberOfRanges >= 2
        else { return nil }
        let range = match.range(at: 1)
        guard range.location != NSNotFound else { return nil }
        return Int(nsText.substring(with: range))
    }
}
