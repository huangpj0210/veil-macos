import Foundation
import Testing
import VeilProtocol
@testable import VeilUI

@Suite struct MarkdownFileLinksTests {
    @Test func parsesWorkspaceAndLineReferencesAndRejectsSymbolsOrURLs() {
        #expect(MarkdownFileLinks.parseCandidate("Sources/App/Main.swift") == MarkdownFileReference(path: "Sources/App/Main.swift"))
        #expect(MarkdownFileLinks.parseCandidate("ConversationView.swift:42") == MarkdownFileReference(path: "ConversationView.swift", line: 42))
        #expect(MarkdownFileLinks.parseCandidate("README.md#L10-L20") == MarkdownFileReference(path: "README.md", line: 10))
        #expect(MarkdownFileLinks.parseCandidate("Packages/VeilKit/Sources/VeilUI/Markdown.swift:120:4") == MarkdownFileReference(path: "Packages/VeilKit/Sources/VeilUI/Markdown.swift", line: 120))
        #expect(MarkdownFileLinks.parseCandidate("./Makefile") == MarkdownFileReference(path: "Makefile"))
        #expect(MarkdownFileLinks.parseCandidate("config.yaml") == MarkdownFileReference(path: "config.yaml"))
        #expect(MarkdownFileLinks.parseCandidate("screenshot.png") == MarkdownFileReference(path: "screenshot.png"))
        #expect(MarkdownFileLinks.parseCandidate("AppIcon.icns") == MarkdownFileReference(path: "AppIcon.icns"))

        #expect(MarkdownFileLinks.parseCandidate("https://example.com/a.swift") == nil)
        #expect(MarkdownFileLinks.parseCandidate("item.status") == nil)
        #expect(MarkdownFileLinks.parseCandidate("VeilTheme.accent") == nil)
        #expect(MarkdownFileLinks.parseCandidate("../secret.swift") == nil)
        #expect(MarkdownFileLinks.parseCandidate("--flag=foo.json") == nil)
        #expect(MarkdownFileLinks.parseCandidate("foo bar.swift") == nil)
        #expect(MarkdownFileLinks.parseCandidate("v1.2.3") == nil)
    }

    @Test func roundTripsInternalURLAndResolvesDiffBeforeDisk() throws {
        let withLine = MarkdownFileReference(path: "Apps/VeilMac/Sources/ConversationView.swift", line: 42)
        let url = try #require(MarkdownFileLinks.url(for: withLine))
        #expect(url.scheme == MarkdownFileLinks.scheme)
        #expect(MarkdownFileLinks.parseURL(url) == withLine)

        let noLine = MarkdownFileReference(path: "Makefile")
        let noLineURL = try #require(MarkdownFileLinks.url(for: noLine))
        #expect(MarkdownFileLinks.parseURL(noLineURL) == noLine)

        let diffHit = MarkdownFileLinks.resolve(
            MarkdownFileReference(path: "ConversationView.swift", line: 42),
            workspaceRoot: "/repo",
            changedPaths: ["Apps/VeilMac/Sources/ConversationView.swift"],
            fileExists: { _ in true }
        )
        #expect(diffHit == MarkdownFileLinks.Resolution(diffPath: "Apps/VeilMac/Sources/ConversationView.swift", filePath: nil))

        let diskHit = MarkdownFileLinks.resolve(
            MarkdownFileReference(path: "Sources/Other.swift"),
            workspaceRoot: "/repo",
            changedPaths: ["Apps/VeilMac/Sources/ConversationView.swift"],
            fileExists: { $0 == "/repo/Sources/Other.swift" }
        )
        #expect(diskHit == MarkdownFileLinks.Resolution(diffPath: nil, filePath: "/repo/Sources/Other.swift"))

        let missing = MarkdownFileLinks.resolve(
            MarkdownFileReference(path: "Missing.swift"),
            workspaceRoot: "/repo",
            changedPaths: [],
            fileExists: { _ in false }
        )
        #expect(missing == MarkdownFileLinks.Resolution(diffPath: nil, filePath: nil))
    }

    @Test @MainActor func inlineAttributedTextOnlyLinksPathsWhenEnabled() {
        let source = "Check `ConversationView.swift:42` and `item.status`"
        let enabled = InlineText.attributed(source, size: 14, enableFileLinks: true)
        var linkedTexts: [String] = []
        for run in enabled.runs where run.link != nil {
            linkedTexts.append(String(enabled[run.range].characters))
            #expect(run.link?.scheme == MarkdownFileLinks.scheme)
        }
        #expect(linkedTexts == ["ConversationView.swift:42"])

        let disabled = InlineText.attributed(source, size: 14, enableFileLinks: false)
        #expect(disabled.runs.allSatisfy { $0.link == nil })
    }

    @Test func tokenFormatDoesNotDoubleCountCachedOrReasoningTokens() {
        let usage = VPUsage.with {
            $0.inputTokens = 10_000
            $0.cachedInputTokens = 7_500
            $0.outputTokens = 2_400
            $0.reasoningTokens = 900
        }
        #expect(TokenFormat.totalTokens(usage) == 12_400)
        #expect(TokenFormat.cacheHitPercent(usage) == 75)
        #expect(!TokenFormat.compact(12_400).isEmpty)
    }

    @Test @MainActor func turnFoldIncludesChangeStatsOnlyWhenFilesEdited() {
        let user = VPItem.with {
            $0.id = "u1"
            $0.turnID = "t1"
            $0.kind = .userMessage
            $0.status = .completed
        }
        let cmd = VPItem.with {
            $0.id = "c1"
            $0.turnID = "t1"
            $0.kind = .command
            $0.status = .completed
        }
        let assistant = VPItem.with {
            $0.id = "a1"
            $0.turnID = "t1"
            $0.kind = .assistantMessage
            $0.status = .completed
            $0.text = "Done"
        }
        let turnWithEdits = VPTurn.with {
            $0.id = "t1"
            $0.ordinal = 1
            $0.status = .completed
            $0.changeStats = .with {
                $0.files = 3
                $0.additions = 42
                $0.deletions = 7
            }
        }
        let presentationWithEdits = TimelinePresentation([user, cmd, assistant], turns: ["t1": turnWithEdits])
        let foldWithEdits = presentationWithEdits.turnFoldsByAnchor["c1"]
        #expect(foldWithEdits?.changeStats?.files == 3)
        #expect(foldWithEdits?.changeStats?.additions == 42)
        #expect(foldWithEdits?.changeStats?.deletions == 7)

        let turnNoEdits = VPTurn.with {
            $0.id = "t1"
            $0.ordinal = 1
            $0.status = .completed
            $0.changeStats = .with { $0.files = 0 }
        }
        let presentationNoEdits = TimelinePresentation([user, cmd, assistant], turns: ["t1": turnNoEdits])
        #expect(presentationNoEdits.turnFoldsByAnchor["c1"]?.changeStats == nil)
    }
}
