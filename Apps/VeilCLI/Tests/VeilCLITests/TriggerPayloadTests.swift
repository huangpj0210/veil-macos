import Foundation
import Testing
@testable import veil

@Suite("Webhook & GitHub trigger payload parser (MA-46)")
struct TriggerPayloadTests {
    @Test func parsesGitHubPullRequestPayload() throws {
        let json = """
        {
          "action": "opened",
          "repository": { "full_name": "veildawn/veil" },
          "pull_request": {
            "number": 42,
            "title": "Harden browser sandbox",
            "body": "Restricts unverified redirects.",
            "html_url": "https://github.com/veildawn/veil/pull/42"
          }
        }
        """
        let parsed = try TriggerPayloadParser.parse(Data(json.utf8))
        #expect(parsed.kind == "pr")
        #expect(parsed.title == "[veildawn/veil] Harden browser sandbox")
        #expect(parsed.body == "Restricts unverified redirects.")
        #expect(parsed.sourceRef == "https://github.com/veildawn/veil/pull/42")
    }

    @Test func parsesGitHubIssueCommentAndWorkflowRunPayloads() throws {
        let issueJson = """
        {
          "issue": { "number": 19, "title": "Leak on close", "body": "Initial report", "html_url": "https://github.com/veildawn/veil/issues/19" },
          "comment": { "body": "@veil reproduce this", "html_url": "https://github.com/veildawn/veil/issues/19#issuecomment-1" }
        }
        """
        let issue = try TriggerPayloadParser.parse(Data(issueJson.utf8))
        #expect(issue.kind == "issue")
        #expect(issue.title == "Leak on close")
        #expect(issue.body == "@veil reproduce this")
        #expect(issue.sourceRef == "https://github.com/veildawn/veil/issues/19#issuecomment-1")

        let ciJson = """
        {
          "workflow_run": { "id": 9001, "name": "CI", "conclusion": "failure", "head_branch": "main", "html_url": "https://github.com/veildawn/veil/actions/runs/9001" }
        }
        """
        let ci = try TriggerPayloadParser.parse(Data(ciJson.utf8))
        #expect(ci.kind == "ci")
        #expect(ci.title == "CI (failure)")
        #expect(ci.body == "Branch: main")
        #expect(ci.sourceRef == "https://github.com/veildawn/veil/actions/runs/9001")
    }

    @Test func parsesGenericWebhookAndRejectsInvalidJSON() throws {
        let generic = """
        {"kind":"custom","title":"Nightly drift check","body":"Check flaky tests","ref":"nightly-2026"}
        """
        let parsed = try TriggerPayloadParser.parse(Data(generic.utf8))
        #expect(parsed == ParsedTriggerPayload(
            kind: "custom",
            title: "Nightly drift check",
            body: "Check flaky tests",
            sourceRef: "nightly-2026"
        ))

        #expect(throws: CLIFailure.self) {
            try TriggerPayloadParser.parse(Data("not json".utf8))
        }
    }
}
