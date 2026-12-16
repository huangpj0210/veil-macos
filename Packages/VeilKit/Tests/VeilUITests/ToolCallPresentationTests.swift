import AppKit
import SwiftUI
import Testing
import VeilProtocol
@testable import VeilUI

@Suite struct ToolCallPresentationTests {
    private func tool(_ name: String, server: String = "veil", args: String = "", result: String = "") -> VPToolCallInfo {
        .with {
            $0.server = server
            $0.tool = name
            $0.argumentsSummary = args
            $0.resultSummary = result
        }
    }

    private func toolItem(_ id: String, _ name: String, server: String = "veil",
                          status: VPItemStatus = .completed, args: String = "", result: String = "") -> VPItem {
        .with {
            $0.id = id
            $0.turnID = "t1"
            $0.kind = .toolCall
            $0.status = status
            $0.toolCall = tool(name, server: server, args: args, result: result)
        }
    }

    @Test @MainActor func generatedImageUsesOnlyCompletedBuiltinLocalResults() {
        let path = "/Users/test/Library/Application Support/Veil/.codex/generated_images/桃花.png"
        let image = toolItem("img", "imageGeneration", server: "", args: "桃花", result: path)
        #expect(ToolCallPresentation.generatedImageURL(for: image)?.path == path)
        let group = ActivityGroup(items: [image])
        #expect(group.summaryIcon == "wand.and.stars")
        #expect(ActivityGroupView.summary(group) == VeilLabels.string("tool.image.generate"))
        #expect(ActivityGroup(items: [image, toolItem("other", "tool")]).singleGeneratedImage == nil)
        for status in [VPItemStatus.inProgress, .failed, .interrupted] {
            var pending = image
            pending.status = status
            #expect(ToolCallPresentation.generatedImageURL(for: pending) == nil)
        }
        for result in ["", "generation failed", "https://example.com/a.png", "/tmp/a.txt", "/tmp/a.png\n/tmp/b.png"] {
            var invalid = image
            invalid.toolCall.resultSummary = result
            #expect(ToolCallPresentation.generatedImageURL(for: invalid) == nil)
        }
        #expect(ToolCallPresentation.generatedImageURL(for: toolItem("a", "imageGeneration", server: "external", result: path)) == nil)
        #expect(ToolCallPresentation.generatedImageURL(for: toolItem("b", "imageView", server: "", result: path)) == nil)
    }

    @Test @MainActor func retryStatusReplacesToolAndClearsOnRecovery() throws {
        var retry = toolItem("r", "retry", server: "", status: .inProgress, result: "request timed out")
        let live = TimelinePresentation([retry], activeTurnID: "t1")
        #expect(live.rows.count == 1)
        #expect(live.sources.isEmpty)
        #expect(live.runningTurns.contains("t1"))
        #expect(live.retryingTurnID == "t1")
        guard case let .notice(item) = try #require(live.rows.first).value else {
            Issue.record("Expected one retry notice")
            return
        }
        #expect(item.error.args["detail"] == "request timed out")
        #expect(TimelinePresentation([item]).rows.isEmpty)
        retry.status = .completed
        #expect(TimelinePresentation([retry], activeTurnID: "t1").rows.isEmpty)
        var failed = item
        failed.status = .failed
        #expect(TimelinePresentation([failed]).rows.count == 1)
        let external = toolItem("external", "retry", server: "another-server")
        #expect(TimelinePresentation([external]).sources == [external])
    }

    @Test @MainActor func retryCountdownRoundsUpAndStopsAtDeadline() {
        let now = Date(timeIntervalSince1970: 100)
        let running = VeilLabels.string("tool.retry.running")
        #expect(RetryStatusView.status(deadline: now.addingTimeInterval(4.2), now: now).contains("5"))
        #expect(RetryStatusView.status(deadline: now.addingTimeInterval(0.1), now: now).contains("1"))
        #expect(RetryStatusView.status(deadline: now, now: now) == running)
        #expect(RetryStatusView.status(deadline: nil, now: now) == running)
    }

    @Test func recognizesBuiltInToolsAcrossProviderPrefixes() {
        #expect(ToolCallPresentation.category(for: tool("veil_browser_snapshot", server: "veil")) == .browser)
        #expect(ToolCallPresentation.category(for: tool("mcp__veil__veil_browser_act", server: "")) == .browser)
        #expect(ToolCallPresentation.category(for: tool("veil.veil_browser_open", server: "")) == .browser)
        #expect(ToolCallPresentation.category(for: tool("veil_share", server: "")) == .host)
        #expect(ToolCallPresentation.category(for: tool("mcp__github__list_issues", server: "")) == .external)
        #expect(ToolCallPresentation.category(for: tool("search", server: "linear")) == .external)
    }

    @Test func browserActParsesFullAndTruncatedStepsWithoutLeakingFilledText() {
        let filled = tool("veil_browser_act", args: #"{"epoch":11,"page":"p1","steps":[{"fill":{"target":"@1","text":"SuperSecretPassword123!"}}]}"#)
        let filledLabel = ToolCallPresentation.label(for: filled, status: .completed)
        #expect(filledLabel == VeilLabels.string("tool.browser.act.fill"))
        #expect(!filledLabel.contains("SuperSecretPassword123!"))

        let truncatedFill = tool("veil_browser_act", args: #"{"epoch":11,"page":"p1","steps":[{"fill":{"target":"@33","text":"mira"#)
        let truncatedLabel = ToolCallPresentation.label(for: truncatedFill, status: .inProgress)
        #expect(truncatedLabel == VeilLabels.string("tool.browser.act.fill.running"))
        #expect(!truncatedLabel.contains("mira"))

        let clicked = tool("veil_browser_act", args: #"{"epoch":11,"page":"p1","steps":[{"click":{"target":"@30"}}]}"#)
        #expect(ToolCallPresentation.label(for: clicked, status: .completed) == VeilLabels.string("tool.browser.act.click"))
        #expect(ToolCallPresentation.label(for: clicked, status: .failed) == VeilLabels.string("tool.browser.act.click.failed"))

        let multiStep = tool("veil_browser_act", args: #"{"epoch":11,"steps":[{"fill":{"target":"@1","text":"a"}},{"click":{"target":"@2"}}]}"#)
        #expect(ToolCallPresentation.label(for: multiStep, status: .completed) == VeilLabels.string("tool.browser.act.steps \(2)"))

        let failedAtStep2 = tool(
            "mcp__veil__veil_browser_act",
            server: "",
            args: #"{"epoch":5,"steps":[{"pointer":{"action":"click","x":631,"y":69}},{"wait":{"expr":"v.currentTime > 25","timeoutMs":30000}}]}"#,
            result: #"{"epoch":5,"failed":{"code":"timeout","step":1,"title":"Demo","url":"https://www.douyin.com/?recommend=1"},"ok":false,"receipts":[{"ms":179,"ok":true,"step":0}]}"# + "\n\nThe wait condition did not hold in time. Look at the page again."
        )
        #expect(ToolCallPresentation.label(for: failedAtStep2, status: .failed)
                == VeilLabels.string("tool.browser.act.steps.failed_at \(2) \(2)"))
        #expect(ToolCallPresentation.label(for: failedAtStep2, status: .completed)
                == VeilLabels.string("tool.browser.act.steps.failed_at \(2) \(2)"))

        let staleMulti = tool(
            "veil_browser_act",
            args: #"{"epoch":1,"steps":[{"pointer":{"action":"click","x":10,"y":10}},{"wait":{"url":"**/ok"}}]}"#,
            result: #"{"error":{"code":"stale_snapshot","epoch":5},"ok":false}"#
        )
        #expect(ToolCallPresentation.label(for: staleMulti, status: .failed)
                == VeilLabels.string("tool.browser.act.steps.failed \(2)"))

        let truncatedMulti = tool("veil_browser_act", args: #"{"epoch":11,"page":"p1","steps":[{"click":{"target":"@17"}},{"fill":{"target":"@18","tex"#)
        #expect(ToolCallPresentation.label(for: truncatedMulti, status: .completed) == VeilLabels.string("tool.browser.act.steps \(2)"))
    }

    @Test func browserOpenNavigateAndSnapshotExtractMeaningfulDetails() {
        let opened = tool("veil_browser_open", args: #"{"url":"https://accounts.google.com/signup?hl=en"}"#)
        #expect(ToolCallPresentation.label(for: opened, status: .completed) == VeilLabels.string("tool.browser.open.host \("accounts.google.com")"))

        let back = tool("veil_browser_navigate", args: #"{"page":"p1","action":"back"}"#)
        #expect(ToolCallPresentation.label(for: back, status: .inProgress) == VeilLabels.string("tool.browser.navigate.back.running"))

        let diff = tool("veil_browser_snapshot", args: #"{"page":"p1","diff":true}"#)
        #expect(ToolCallPresentation.label(for: diff, status: .completed) == VeilLabels.string("tool.browser.snapshot.diff"))

        let full = tool("veil_browser_snapshot", args: #"{"page":"p1"}"#)
        #expect(ToolCallPresentation.label(for: full, status: .completed) == VeilLabels.string("tool.browser.snapshot"))

        let share = tool("veil_share", args: #"{"title":"Review"}"#)
        #expect(ToolCallPresentation.label(for: share, status: .completed) == VeilLabels.string("tool.host.share"))
        #expect(ToolCallPresentation.icon(for: share) == "square.and.arrow.up")
    }

    @Test func externalToolsFormatServerAndToolCleanly() {
        let external = tool("search_issues", server: "linear")
        #expect(ToolCallPresentation.label(for: external, status: .completed) == "linear · search_issues")
        #expect(ToolCallPresentation.label(for: external, status: .inProgress) == VeilLabels.string("activity.running.tool \("linear · search_issues")"))

        let prefixed = tool("mcp__context7__query_docs", server: "")
        #expect(ToolCallPresentation.label(for: prefixed, status: .completed) == "context7 · query_docs")
    }

    @Test @MainActor func activityGroupCountsBrowserToolsAndUsesLatestToolFailure() {
        let snap1 = toolItem("t1", "veil_browser_snapshot", status: .completed)
        let failedClick = toolItem("t2", "veil_browser_act", status: .failed)
        let recoveredClick = toolItem("t3", "veil_browser_act", status: .completed)
        let thought = VPItem.with {
            $0.id = "r1"
            $0.turnID = "t1"
            $0.kind = .reasoning
            $0.status = .completed
            $0.text = "Retried click"
        }

        let recoveredGroup = ActivityGroup(items: [snap1, failedClick, recoveredClick, thought])
        #expect(recoveredGroup.browserActionCount == 3)
        #expect(recoveredGroup.otherToolCount == 0)
        #expect(recoveredGroup.summaryIcon == "globe")
        #expect(recoveredGroup.hasFailure)
        #expect(!recoveredGroup.latestToolFailed)
        #expect(ActivityGroupView.summary(recoveredGroup).lowercased() == VeilLabels.string("activity.browser \(3)").lowercased())

        let trailingFailGroup = ActivityGroup(items: [snap1, failedClick, thought])
        #expect(trailingFailGroup.latestToolFailed)

        let ext = toolItem("t4", "fetch", server: "github", status: .completed)
        let mixedGroup = ActivityGroup(items: [snap1, ext])
        #expect(mixedGroup.browserActionCount == 1)
        #expect(mixedGroup.otherToolCount == 1)
        #expect(mixedGroup.summaryIcon == "hammer")
    }

    @Test func formattedPayloadPrettyPrintsValidJSONAndKeepsTruncatedText() {
        let pretty = ToolCallPresentation.formattedPayload(#"{"b":2,"a":1}"#)
        #expect(pretty.contains("\n"))
        #expect(pretty.contains("\"a\" : 1"))

        let mixed = #"{"epoch":5,"failed":{"code":"timeout","step":1},"ok":false}"# + "\n\nThe wait condition did not hold in time. Look at the page again."
        let formattedMixed = ToolCallPresentation.formattedPayload(mixed)
        #expect(formattedMixed.contains("\"failed\" : {\n"))
        #expect(formattedMixed.contains("\"code\" : \"timeout\""))
        #expect(formattedMixed.hasSuffix("\n\nThe wait condition did not hold in time. Look at the page again."))

        let truncated = #"{"epoch":11,"steps":[{"fill":"#
        #expect(ToolCallPresentation.formattedPayload(truncated) == truncated)
    }

    @Test func classifiesReadSearchAndWebFetchToolsAndShortensPaths() {
        let root = "/Users/demo/project"
        let read = tool("Read", server: "", args: #"{"file_path":"/Users/demo/project/Sources/App.swift"}"#)
        #expect(ToolCallPresentation.category(for: read) == .read)
        #expect(ToolCallPresentation.icon(for: read) == "eye")
        #expect(ToolCallPresentation.label(for: read, status: .completed, workspaceRoot: root)
                == VeilLabels.string("tool.read.file \("Sources/App.swift")"))

        let glob = tool("Glob", server: "", args: #"{"pattern":"**/*.swift"}"#)
        #expect(ToolCallPresentation.category(for: glob) == .fileSearch)
        #expect(ToolCallPresentation.icon(for: glob) == "magnifyingglass")
        #expect(ToolCallPresentation.label(for: glob, status: .inProgress, workspaceRoot: root)
                == VeilLabels.string("tool.search.files.query.running \("**/*.swift")"))

        let grep = tool("Grep", server: "", args: #"{"pattern":"TurnFold"}"#)
        #expect(ToolCallPresentation.category(for: grep) == .codeSearch)
        #expect(ToolCallPresentation.label(for: grep, status: .completed, workspaceRoot: root)
                == VeilLabels.string("tool.search.code.query \("TurnFold")"))

        let fetch = tool("WebFetch", server: "", args: #"{"url":"https://docs.swift.org/guide"}"#)
        #expect(ToolCallPresentation.category(for: fetch) == .webFetch)
        #expect(ToolCallPresentation.icon(for: fetch) == "globe")
        #expect(ToolCallPresentation.label(for: fetch, status: .completed, workspaceRoot: root)
                == VeilLabels.string("tool.webfetch.host \("docs.swift.org")"))
    }

    @Test @MainActor func activityGroupDeduplicatesReadsAndSummarizesSearchTools() {
        let r1 = toolItem("r1", "Read", server: "", args: #"{"file_path":"/w/a.swift"}"#)
        let r2 = toolItem("r2", "Read", server: "", args: #"{"file_path":"/w/a.swift"}"#)
        let r3 = toolItem("r3", "read_file", server: "", args: #"{"path":"/w/b.swift"}"#)
        let readsOnly = ActivityGroup(items: [r1, r2, r3])
        #expect(readsOnly.readCount == 2)
        #expect(readsOnly.otherToolCount == 0)
        #expect(readsOnly.summaryIcon == "eye")
        #expect(ActivityGroupView.summary(readsOnly).lowercased() == VeilLabels.string("activity.reads \(2)").lowercased())

        let g1 = toolItem("g1", "Glob", server: "", args: #"{"pattern":"*.swift"}"#)
        let g2 = toolItem("g2", "Grep", server: "", args: #"{"pattern":"foo"}"#)
        let searchOnly = ActivityGroup(items: [g1, g2])
        #expect(searchOnly.fileSearchCount == 1)
        #expect(searchOnly.codeSearchCount == 1)
        #expect(searchOnly.summaryIcon == "magnifyingglass")
    }

    @Test func activityPathFormatterAndCommandPresentationSimplifyShellAndPaths() {
        let root = "/Users/demo/repo"
        #expect(ActivityPathFormatter.relative("/Users/demo/repo", workspaceRoot: root) == ".")
        #expect(ActivityPathFormatter.relative("/private/Users/demo/repo/Sources/Foo.swift", workspaceRoot: root) == "/private/Users/demo/repo/Sources/Foo.swift")
        #expect(ActivityPathFormatter.relative("/private/var/folders/work/Sources/Foo.swift", workspaceRoot: "/var/folders/work") == "Sources/Foo.swift")
        #expect(ActivityPathFormatter.relative("/custom/file.swift", workspaceRoot: "/private/custom") == "/custom/file.swift")
        #expect(ActivityPathFormatter.relative("/opt/homebrew/bin/rg", workspaceRoot: root) == "/opt/homebrew/bin/rg")

        let zshWrapped = #"/bin/zsh -lc "cd /Users/demo/repo && swift test --filter ToolCallPresentationTests""#
        #expect(CommandPresentation.displayText(zshWrapped, workspaceRoot: root) == "swift test --filter ToolCallPresentationTests")

        let bashWrapped = #"/bin/bash -c 'cat /Users/demo/repo/README.md'"#
        #expect(CommandPresentation.displayText(bashWrapped, workspaceRoot: root) == "cat README.md")

        #expect(CommandPresentation.displayText("git status --short", workspaceRoot: root) == "git status --short")
    }

    @Test func detectsBusinessLevelErrorsInToolResults() {
        #expect(ToolCallPresentation.resultIndicatesFailure(#"{"isError":true,"content":[{"type":"text","text":"bad"}]}"#))
        #expect(ToolCallPresentation.resultIndicatesFailure(#"{"ok":false,"error":"no_match"}"#))
        #expect(ToolCallPresentation.resultIndicatesFailure(#"{"structuredContent":{"success":false}}"#))
        #expect(ToolCallPresentation.resultIndicatesFailure(#"[{"type":"text","text":"{\"is_error\":true}"}]"#))
        #expect(ToolCallPresentation.resultIndicatesFailure(#"[{"type":"text","text":"{\"ok\":false,\"failed\":{\"code\":\"timeout\"}}\n\nThe wait condition did not hold in time."}]"#))
        #expect(ToolCallPresentation.resultIndicatesFailure(#"{"ok":false,"detail":"trunc"#))
        #expect(!ToolCallPresentation.resultIndicatesFailure(#"{"ok":true,"epoch":12}"#))
        #expect(!ToolCallPresentation.resultIndicatesFailure("plain text output"))

        let falseSuccess = toolItem("m1", "veil_browser_act", status: .completed, result: #"{"ok":false,"error":"no_match"}"#)
        #expect(falseSuccess.isEffectivelyFailed)
        let group = ActivityGroup(items: [falseSuccess])
        #expect(group.hasFailure)
        #expect(group.latestToolFailed)
    }

    @Test @MainActor func terminalAssistantIDsFoldLookupAndTimelineSearchWorkTogether() {
        func turn(_ id: String, ordinal: UInt32) -> VPTurn {
            .with { $0.id = id; $0.ordinal = ordinal; $0.status = .completed }
        }
        func msg(_ id: String, _ kind: VPItemKind, turn: String, text: String) -> VPItem {
            .with { $0.id = id; $0.turnID = turn; $0.kind = kind; $0.status = .completed; $0.text = text }
        }
        let items = [
            msg("u1", .userMessage, turn: "t1", text: "Check build"),
            toolItem("tc1", "veil_browser_open", status: .completed, args: #"{"url":"https://example.com"}"#),
            msg("a1", .assistantMessage, turn: "t1", text: "Retrying now"),
            msg("a2", .assistantMessage, turn: "t1", text: "Build succeeded"),
        ]
        let view = TimelinePresentation(items, turns: ["t1": turn("t1", ordinal: 1)], activeTurnID: nil)
        #expect(view.terminalAssistantItemIDs == ["a2"])
        #expect(view.foldTurnID(for: "tc1") == "t1")
        #expect(view.foldTurnID(for: "a1") == "t1")
        #expect(view.foldTurnID(for: "a2") == nil)

        let rawRows = view.rows.map(\.value)
        #expect(TimelineSearch.matchingRowIDs(in: rawRows, query: "example.com") == ["tc1"])
        #expect(TimelineSearch.matchingRowIDs(in: rawRows, query: "succeeded") == ["a2"])
        #expect(TimelineSearch.matchingRowIDs(in: rawRows, query: "  ").isEmpty)
    }

    @Test @MainActor func browserGroupSummarizesUniqueDomainsAndRetryCatalogBuildsModelChoices() {
        let openGoogle = toolItem("b1", "veil_browser_open", args: #"{"url":"https://accounts.google.com/signup"}"#)
        let navGithub = toolItem("b2", "veil_browser_navigate", args: #"{"url":"https://github.com/login"}"#)
        let openGoogleAgain = toolItem("b3", "veil_browser_open", args: #"{"url":"https://accounts.google.com/signin"}"#)
        let navTruncated = toolItem("b4", "veil_browser_open", args: #"{"url":"https://docs.swift.org/guide"#)

        #expect(ToolCallPresentation.browserHost(for: openGoogle.toolCall) == "accounts.google.com")
        #expect(ToolCallPresentation.browserHost(for: navTruncated.toolCall) == "docs.swift.org")

        let oneHost = ActivityGroup(items: [openGoogle, openGoogleAgain])
        #expect(oneHost.browserHosts == ["accounts.google.com"])
        #expect(ActivityGroupView.summary(oneHost).contains("accounts.google.com"))

        let twoHosts = ActivityGroup(items: [openGoogle, navGithub])
        #expect(twoHosts.browserHosts == ["accounts.google.com", "github.com"])
        #expect(ActivityGroupView.summary(twoHosts).contains("accounts.google.com, github.com"))

        let threeHosts = ActivityGroup(items: [openGoogle, navGithub, navTruncated])
        #expect(threeHosts.browserHosts == ["accounts.google.com", "github.com", "docs.swift.org"])
        #expect(ActivityGroupView.summary(threeHosts).contains("+2"))

        let codex = VPProviderInstance.with {
            $0.id = "codex-1"
            $0.driver = "codex"
            $0.displayName = "Codex"
            $0.state = .ready
            $0.models = [
                .with { $0.id = "gpt-5.6-luna"; $0.displayName = "GPT-5.6 Luna"; $0.isDefault = true },
                .with { $0.id = "hidden-m"; $0.hidden = true },
            ]
        }
        let replay = VPProviderInstance.with {
            $0.id = "replay-1"
            $0.driver = "replay"
            $0.displayName = "Replay"
            $0.state = .ready
            $0.capabilities = .with { $0.isSynthetic = true }
        }
        let selection = VPModelSelection.with { $0.instanceID = "codex-1"; $0.model = "gpt-5.6-luna" }
        let groups = RetryModelCatalog.groups(providers: [replay, codex], currentSelection: selection)
        #expect(groups.map(\.id) == ["codex-1"])
        #expect(groups[0].choices.map(\.id) == ["codex-1:gpt-5.6-luna"])
        #expect(groups[0].choices[0].isCurrent)
    }

    @Test func acpToolTitlesAndUppercasePathKeysClassifyCleanly() {
        let root = "/Users/demo/repo"
        let kiroWindow = toolItem("kw", "@veil/veil_window_run", server: "", args: #"{"seconds":5}"#)
        #expect(ToolCallPresentation.category(for: kiroWindow.toolCall) == .host)
        #expect(ToolCallPresentation.icon(for: kiroWindow.toolCall) == "gauge.with.needle")

        let agyBrowser = toolItem("ab", "MCP Tool veil_browser_open", server: "", args: #"{"url":"https://swift.org"}"#)
        #expect(ToolCallPresentation.category(for: agyBrowser.toolCall) == .browser)
        #expect(ToolCallPresentation.browserHost(for: agyBrowser.toolCall) == "swift.org")

        let agyReadUpper = toolItem("ar1", "File Packages/VeilKit/Package.swift", server: "",
                                    args: #"{"Path":"/Users/demo/repo/Packages/VeilKit/Package.swift"}"#)
        #expect(ToolCallPresentation.category(for: agyReadUpper.toolCall) == .read)
        #expect(ToolCallPresentation.readFilePath(for: agyReadUpper.toolCall) == "/Users/demo/repo/Packages/VeilKit/Package.swift")

        let kimiReadTitleOnly = toolItem("kr1", "Reading Apps/VeilMac/Sources/MainView.swift", server: "", args: "")
        #expect(ToolCallPresentation.category(for: kimiReadTitleOnly.toolCall) == .read)
        #expect(ToolCallPresentation.readFilePath(for: kimiReadTitleOnly.toolCall) == "Apps/VeilMac/Sources/MainView.swift")
        #expect(ToolCallPresentation.label(for: kimiReadTitleOnly.toolCall, status: .completed, workspaceRoot: root)
            .contains("MainView.swift"))

        let kiroRead = toolItem("kr2", "Read File", server: "", args: #"{"path":"/Users/demo/repo/README.md"}"#)
        #expect(ToolCallPresentation.category(for: kiroRead.toolCall) == .read)

        let kimiSearch = toolItem("ks1", "Searching InspectorPanels", server: "", args: "")
        #expect(ToolCallPresentation.category(for: kimiSearch.toolCall) == .codeSearch)
        #expect(ToolCallPresentation.label(for: kimiSearch.toolCall, status: .completed).contains("InspectorPanels"))

        let kiroFetch = toolItem("kf1", "Fetch URL", server: "", args: #"{"url":"https://developer.apple.com/documentation"}"#)
        #expect(ToolCallPresentation.category(for: kiroFetch.toolCall) == .webFetch)
        #expect(ToolCallPresentation.label(for: kiroFetch.toolCall, status: .completed).contains("developer.apple.com"))

        let kiroExternal = toolItem("ke1", "@codegraph/codegraph_explore", server: "", args: "{}")
        #expect(ToolCallPresentation.label(for: kiroExternal.toolCall, status: .completed) == "codegraph · codegraph_explore")
    }

    @Test func devinOpenCodeCodexAndClaudeToolsLocalizeCleanly() {
        let root = "/Users/demo/repo"

        // Devin "Calling/Called <tool> from <server>"
        let devinEvalRunning = toolItem("d1", "Calling veil_browser_eval from veil", server: "", status: .inProgress, args: #"{"page":"p1"}"#)
        #expect(ToolCallPresentation.category(for: devinEvalRunning.toolCall) == .browser)
        #expect(ToolCallPresentation.icon(for: devinEvalRunning.toolCall) == "globe")
        #expect(ToolCallPresentation.label(for: devinEvalRunning.toolCall, status: .inProgress) == VeilLabels.string("tool.browser.eval.running"))

        let devinOpenDone = toolItem("d2", "Called veil_browser_open from veil", server: "", args: #"{"url":"https://www.douyin.com/"}"#)
        #expect(ToolCallPresentation.category(for: devinOpenDone.toolCall) == .browser)
        #expect(ToolCallPresentation.browserHost(for: devinOpenDone.toolCall) == "www.douyin.com")
        #expect(ToolCallPresentation.label(for: devinOpenDone.toolCall, status: .completed) == VeilLabels.string("tool.browser.open.host \("www.douyin.com")"))

        let devinExternal = toolItem("d3", "Called list_issues from github", server: "", status: .inProgress)
        #expect(ToolCallPresentation.category(for: devinExternal.toolCall) == .external)
        #expect(ToolCallPresentation.label(for: devinExternal.toolCall, status: .completed) == "github · list_issues")
        #expect(ToolCallPresentation.label(for: devinExternal.toolCall, status: .inProgress) == VeilLabels.string("activity.running.tool \("github · list_issues")"))

        let nonVeilBrowser = toolItem("d4", "Called veil_browser_open from github", server: "")
        #expect(ToolCallPresentation.category(for: nonVeilBrowser.toolCall) == .external)

        // OpenCode double-prefixed veil_veil_*
        let openCodeServer = toolItem("oc1", "veil_veil_browser_act", server: "veil", args: #"{"steps":[{"click":{"target":"@1"}}]}"#)
        #expect(ToolCallPresentation.category(for: openCodeServer.toolCall) == .browser)
        #expect(ToolCallPresentation.label(for: openCodeServer.toolCall, status: .completed) == VeilLabels.string("tool.browser.act.click"))

        let openCodeBare = toolItem("oc2", "veil_veil_browser_act", server: "", status: .inProgress, args: #"{"steps":[{"fill":{"target":"@1","text":"hi"}}]}"#)
        #expect(ToolCallPresentation.category(for: openCodeBare.toolCall) == .browser)
        #expect(ToolCallPresentation.label(for: openCodeBare.toolCall, status: .inProgress) == VeilLabels.string("tool.browser.act.fill.running"))

        // Devin built-in titles
        let readShell = toolItem("ds1", "Read shell", server: "", status: .inProgress)
        #expect(ToolCallPresentation.category(for: readShell.toolCall) == .builtin)
        #expect(ToolCallPresentation.icon(for: readShell.toolCall) == "terminal")
        #expect(ToolCallPresentation.label(for: readShell.toolCall, status: .inProgress) == VeilLabels.string("tool.shell.read.running"))
        #expect(ToolCallPresentation.label(for: readShell.toolCall, status: .completed) == VeilLabels.string("tool.shell.read"))

        let readingShell = toolItem("ds2", "Reading shell", server: "")
        #expect(ToolCallPresentation.category(for: readingShell.toolCall) == .builtin)

        let listedMCP = toolItem("dm1", "Listed MCP tools for veil", server: "")
        #expect(ToolCallPresentation.category(for: listedMCP.toolCall) == .builtin)
        #expect(ToolCallPresentation.icon(for: listedMCP.toolCall) == "puzzlepiece.extension")
        #expect(ToolCallPresentation.label(for: listedMCP.toolCall, status: .completed) == VeilLabels.string("tool.mcp.list_tools.server \("veil")"))
        #expect(ToolCallPresentation.label(for: listedMCP.toolCall, status: .inProgress) == VeilLabels.string("tool.mcp.list_tools.server.running \("veil")"))

        let fetchedURL = toolItem("df1", "Fetched https://www.chinanews.com.cn/life/2026/12-11/10746931.shtml", server: "")
        #expect(ToolCallPresentation.category(for: fetchedURL.toolCall) == .webFetch)
        #expect(ToolCallPresentation.icon(for: fetchedURL.toolCall) == "globe")
        #expect(ToolCallPresentation.label(for: fetchedURL.toolCall, status: .completed) == VeilLabels.string("tool.webfetch.host \("www.chinanews.com.cn")"))
        #expect(ToolCallPresentation.label(for: fetchedURL.toolCall, status: .inProgress) == VeilLabels.string("tool.webfetch.host.running \("www.chinanews.com.cn")"))

        let searchedWeb = toolItem("dw1", "Searched web for swift concurrency", server: "")
        #expect(ToolCallPresentation.category(for: searchedWeb.toolCall) == .webSearch)
        #expect(ToolCallPresentation.icon(for: searchedWeb.toolCall) == "globe")
        #expect(ToolCallPresentation.label(for: searchedWeb.toolCall, status: .completed) == VeilLabels.string("tool.websearch.query \("swift concurrency")"))
        #expect(ToolCallPresentation.label(for: searchedWeb.toolCall, status: .inProgress) == VeilLabels.string("activity.running.search \("swift concurrency")"))

        let webGroup = ActivityGroup(items: [searchedWeb, fetchedURL])
        #expect(webGroup.otherToolCount == 0)
        #expect(webGroup.searchCount == 1)
        #expect(webGroup.webFetchCount == 1)
        #expect(webGroup.summaryIcon == "globe")

        // Codex & Claude built-in tools
        let imgView = toolItem("cx1", "imageView", server: "", args: "/Users/demo/repo/Assets/preview.png")
        #expect(ToolCallPresentation.category(for: imgView.toolCall) == .builtin)
        #expect(ToolCallPresentation.icon(for: imgView.toolCall) == "photo")
        #expect(ToolCallPresentation.label(for: imgView.toolCall, status: .completed, workspaceRoot: root)
            == VeilLabels.string("tool.image.view.path \("Assets/preview.png")"))

        let imgGen = toolItem("cx2", "imageGeneration", server: "")
        #expect(ToolCallPresentation.category(for: imgGen.toolCall) == .builtin)
        #expect(ToolCallPresentation.icon(for: imgGen.toolCall) == "wand.and.stars")
        #expect(ToolCallPresentation.label(for: imgGen.toolCall, status: .inProgress) == VeilLabels.string("tool.image.generate.running"))

        let retry = toolItem("cx3", "retry", server: "")
        #expect(ToolCallPresentation.category(for: retry.toolCall) == .builtin)
        #expect(ToolCallPresentation.icon(for: retry.toolCall) == "arrow.clockwise")
        #expect(ToolCallPresentation.label(for: retry.toolCall, status: .completed) == VeilLabels.string("tool.retry"))

        let toolSearch = toolItem("cl1", "ToolSearch", server: "")
        #expect(ToolCallPresentation.category(for: toolSearch.toolCall) == .builtin)
        #expect(ToolCallPresentation.label(for: toolSearch.toolCall, status: .completed) == VeilLabels.string("tool.tool_search"))

        let skill = toolItem("cl2", "Skill", server: "", args: #"{"skill":"foo"}"#)
        #expect(ToolCallPresentation.category(for: skill.toolCall) == .builtin)
        #expect(ToolCallPresentation.icon(for: skill.toolCall) == "sparkles")
        #expect(ToolCallPresentation.label(for: skill.toolCall, status: .completed) == VeilLabels.string("tool.skill.name \("foo")"))

        let killShell = toolItem("cl3", "KillShell", server: "")
        #expect(ToolCallPresentation.category(for: killShell.toolCall) == .builtin)
        #expect(ToolCallPresentation.label(for: killShell.toolCall, status: .completed) == VeilLabels.string("tool.shell.stop"))

        let todoRead = toolItem("cl4", "TodoRead", server: "")
        #expect(ToolCallPresentation.category(for: todoRead.toolCall) == .builtin)
        #expect(ToolCallPresentation.label(for: todoRead.toolCall, status: .completed) == VeilLabels.string("tool.todo.read"))

        let todoWrite = toolItem("cl5", "TodoWrite", server: "")
        #expect(ToolCallPresentation.category(for: todoWrite.toolCall) == .builtin)
        #expect(ToolCallPresentation.label(for: todoWrite.toolCall, status: .completed) == VeilLabels.string("tool.todo.write"))

        let enterPlan = toolItem("cl6", "EnterPlanMode", server: "")
        #expect(ToolCallPresentation.category(for: enterPlan.toolCall) == .builtin)
        #expect(ToolCallPresentation.label(for: enterPlan.toolCall, status: .completed) == VeilLabels.string("tool.plan.enter"))

        let exitPlan = toolItem("cl7", "ExitPlanMode", server: "")
        #expect(ToolCallPresentation.category(for: exitPlan.toolCall) == .builtin)
        #expect(ToolCallPresentation.label(for: exitPlan.toolCall, status: .completed) == VeilLabels.string("tool.plan.exit"))
    }

    @Test @MainActor func activityGroupKeepsOpenBrowserPillOnHeadingRowBelowThoughtLine() {
        _ = NSApplication.shared

        func fittedHeight<V: View>(_ view: V, width: CGFloat) -> CGFloat {
            let controller = NSHostingController(rootView: view.frame(width: width, alignment: .leading))
            return controller.sizeThatFits(in: CGSize(width: width, height: 1000)).height
        }

        let openTool = toolItem(
            "b1",
            "veil_browser_open",
            status: .completed,
            args: #"{"url":"https://www.xiaohongshu.com/explore"}"#
        )
        let navTool = toolItem(
            "b2",
            "veil_browser_navigate",
            status: .completed,
            args: #"{"url":"https://accounts.xiaohongshu.com/login"}"#
        )
        let longHostGroup = ActivityGroup(items: [openTool, navTool])
        let narrowHeight = fittedHeight(
            ActivityGroupView(longHostGroup, turnActive: false)
                .environment(\.veilOpenBrowser, TimelineVoidAction {}),
            width: 220
        )
        #expect(narrowHeight <= 28)

        let liveThought = VPItem.with {
            $0.id = "r1"
            $0.turnID = "t1"
            $0.kind = .reasoning
            $0.status = .inProgress
            $0.text = "先查看小红书搜索结果里的热点图文内容。"
        }
        let liveGroup = ActivityGroup(items: [openTool, liveThought])
        let withoutPillHeight = fittedHeight(
            ActivityGroupView(liveGroup, turnActive: true, isLiveTrailing: true)
                .environment(\.veilToolDensity, .standard),
            width: 310
        )
        let withPillHeight = fittedHeight(
            ActivityGroupView(liveGroup, turnActive: true, isLiveTrailing: true)
                .environment(\.veilToolDensity, .standard)
                .environment(\.veilOpenBrowser, TimelineVoidAction {}),
            width: 310
        )
        #expect(withPillHeight - withoutPillHeight <= 8)
    }
}
