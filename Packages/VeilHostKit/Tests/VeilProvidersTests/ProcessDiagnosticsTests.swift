import Foundation
import Testing
import VeilEngine
import VeilProtocol
import VeilSystem
@testable import VeilProviders

@Suite("Process exit diagnostics")
struct ProcessDiagnosticsTests {
    /// SEC-03: the tail is stored and shown, so nothing credential-shaped survives.
    @Test func secretsNeverSurviveRedaction() {
        let secrets = [
            "sk-ant-api03-AbCdEfGhIjKlMnOpQrStUvWxYz0123456789",
            "sk-proj-ZYXWVUTSRQPONMLKJIHGFEDCBA9876543210",
            "ghp_0123456789abcdefghijABCDEFGHIJ012345",
            "xai-ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789",
            "AIzaSyA1B2C3D4E5F6G7H8I9J0KLMNOPQRSTUVWX",
            "AKIAIOSFODNN7EXAMPLE",
            "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dBjftJeZ4CVPmB92K27uhbUJU1p1r_wW1gFWFOEjXk",
            "hunter2hunter2",
        ]
        let lines = [
            "error: request failed with Authorization: Bearer \(secrets[0])",
            "OPENAI_API_KEY=\(secrets[1]) was rejected",
            "{\"token\": \"\(secrets[2])\", \"ok\": false}",
            "XAI_API_KEY: \(secrets[3])",
            "using key \(secrets[4])",
            "aws_access_key_id=\(secrets[5])",
            "id token \(secrets[6]) expired",
            "connecting to https://user:\(secrets[7])@proxy.example.com:8080 failed",
        ]
        for (line, secret) in zip(lines, secrets) {
            let redacted = ProcessDiagnostics.redact(line)
            #expect(!redacted.contains(secret), "\(line) → \(redacted)")
            #expect(redacted.contains("[redacted]"), "\(line) → \(redacted)")
        }
    }

    /// Shapes the first set of rules let through when probed.
    @Test func lessObviousSecretShapesAreAlsoRemoved() {
        let cases: [(line: String, secret: String)] = [
            ("Authorization: Basic dXNlcjpwYXNzd29yZA==", "dXNlcjpwYXNzd29yZA=="),
            ("x-api-key: 9f8e7d6c5b4a39281706", "9f8e7d6c5b4a39281706"),
            ("Cookie: session=abc123def456; theme=dark", "abc123def456"),
            ("--api-key dummy-api-key-for-redaction", "dummy-api-key-for-redaction"),
            ("https://api.example.com/v1?api_key=zzz111yyy222&x=1", "zzz111yyy222"),
            ("https://hooks.example.com/services/T000/B000/XXXXXXXXXXXXXXXXXXXXXXXX", "XXXXXXXXXXXXXXXXXXXXXXXX"),
            ("glpat-AbCdEfGhIjKlMnOpQrSt", "glpat-AbCdEfGhIjKlMnOpQrSt"),
            ("opaque AbCdEfGhIjKlMnOpQrStUvWx0123456789 value", "AbCdEfGhIjKlMnOpQrStUvWx0123456789"),
            ("sha256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08", "9f86d081884c7d659a2feaa0c55ad015"),
            ("-----BEGIN OPENSSH PRIVATE KEY----- b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtz", "b3BlbnNzaC1rZXktdjEA"),
            // Base64 contains `/`: no half of a split value may be left behind.
            ("value QWxhZGRpbjpvcGVu/IHNlc2FtZSBhbmQgbW9yZQ0123 here", "QWxhZGRpbjpvcGVu"),
            ("value IHNlc2FtZSBhbmQgbW9yZQ0123/QWxhZGRpbjpvcGVu here", "QWxhZGRpbjpvcGVu"),
        ]
        for (line, secret) in cases {
            let redacted = ProcessDiagnostics.redact(line)
            #expect(!redacted.contains(secret), "\(line) → \(redacted)")
        }
    }

    /// The account's identity is not a credential, but it does not belong in a
    /// stored error either (PRV-10).
    @Test func accountIdentityIsRemoved() {
        #expect(ProcessDiagnostics.redact("Signed in as jane.doe@example.com") == "Signed in as [redacted]")
        #expect(ProcessDiagnostics.redact("ENOENT: no such file or directory, open '/Users/jane.doe/.config/agent/settings.json'")
            == "ENOENT: no such file or directory, open '~/.config/agent/settings.json'")
        #expect(ProcessDiagnostics.redact("reading /home/jane/.agent/config") == "reading ~/.agent/config")
    }

    /// Redaction that eats the diagnosis is not worth having.
    @Test func ordinaryDiagnosticsStayReadable() {
        let lines = [
            "Error: connect ECONNREFUSED 127.0.0.1:4096",
            "thread 'main' panicked at src/main.rs:42:9: called `Option::unwrap()` on a `None` value",
            "thread 'tokio-runtime-worker' panicked at crates/agent-core/src/session/manager.rs:412:17",
            "fatal: unable to access 'https://example.com/repo.git/': Could not resolve host",
            "Error: listen EADDRINUSE: address already in use :::4096",
            "OPENAI_API_KEY is not set",
            "invalid token at line 3 column 9",
            "unexpected token '}' in JSON at position 42",
            "Error: ENOENT, open '/work/project/node_modules/some-very-long-package-name-here/index.js'",
            "at processTicksAndRejections (node:internal/process/task_queues:105:5)",
            "at Object.<anonymous> (/opt/app/dist/chunk-ABCDEFGH12345678.js:1:2345)",
            "failed to load model claude-sonnet-4-5-20250929 from provider",
            "com.veildawn.veil.provider-api-keys lookup failed",
            "Session ID: 0199a3f2-7b1c-7d2e-9f00-aabbccddeeff",
        ]
        for line in lines {
            #expect(ProcessDiagnostics.redact(line) == line)
        }
    }

    /// A redacted segment leaves the rest of the path or URL in place.
    @Test func redactionKeepsTheSurroundingPath() {
        #expect(ProcessDiagnostics.redact("/var/folders/vd/q354p15d5t96vwzzzw5k8h8w0000gn/T/veil-mcp-1.json")
            == "/var/folders/vd/[redacted]/T/veil-mcp-1.json")
        #expect(ProcessDiagnostics.redact("open '/work/MyProject/9f86d081884c7d659a2feaa0c55ad015a3bf4f1b/Sources/main.swift'")
            == "open '/work/MyProject/[redacted]/Sources/main.swift'")
        #expect(ProcessDiagnostics.redact("https://hooks.example.com/services/T000/B000/XXXXXXXXXXXXXXXXXXXXXXXX")
            == "https://hooks.example.com/services/T000/B000/[redacted]")
    }

    @Test func summaryKeepsTheLastLinesAndStripsTerminalControl() {
        var text = ""
        for index in 1...20 { text += "line \(index)\n" }
        text += "\u{1B}[31mError:\u{1B}[0m model service unavailable\r\n\n"
        let summary = ProcessDiagnostics.summary(Data(text.utf8))
        #expect(summary == "line 16\nline 17\nline 18\nline 19\nline 20\nError: model service unavailable")
        #expect(ProcessDiagnostics.summary(Data()) == nil)
        #expect(ProcessDiagnostics.summary(Data("\n  \n\u{1B}[0m\n".utf8)) == nil)
    }

    @Test func summaryIsBounded() {
        let long = String(repeating: "word ", count: 1000)
        let summary = ProcessDiagnostics.summary(Data(long.utf8))
        #expect((summary?.count ?? 0) <= ProcessDiagnostics.maxCharacters + 1)
        #expect(summary?.hasPrefix("…") == true)
    }

    @Test func attachAddsDetailOnlyWhenThereIsSomethingToSay() {
        let tail = StderrTailBuffer()
        let base = DomainError(VPErrorCode.providerProcessExited, ["driver": "kimi", "status": "1"])
        #expect(ProcessDiagnostics.attach(tail, to: base) == base)
        #expect(ProcessDiagnostics.attach(nil, to: base) == base)
        tail.append(Data("Error: config file is not valid TOML\n".utf8))
        let attached = ProcessDiagnostics.attach(tail, to: base)
        #expect(attached.args["detail"] == "Error: config file is not valid TOML")
        #expect(attached.args["driver"] == "kimi" && attached.args["status"] == "1")
        // An adapter's own detail is never overwritten.
        let own = DomainError(VPErrorCode.providerProcessExited, ["detail": "mine"])
        #expect(ProcessDiagnostics.attach(tail, to: own).args["detail"] == "mine")
    }

    /// A real child: what it wrote to stderr just before exiting is in the tail
    /// once the reader has settled.
    @Test func tailHoldsWhatARealProcessWroteBeforeExiting() async throws {
        let process = try ChildProcess(executable: "/bin/sh",
                                       arguments: ["-c", "echo 'fatal: cannot read config' >&2; exit 3"],
                                       environment: [:], directory: nil)
        let tail = StderrTailBuffer()
        tail.drain(process.stderr)
        Task.detached { for await _ in process.stdout {} }
        let status = await process.wait()
        await tail.settle()
        #expect(status == 3)
        #expect(tail.summary() == "fatal: cannot read config")
    }

    /// A grandchild that keeps stderr open must not hold up the exit report.
    @Test func settleDoesNotWaitForAnInheritedDescriptor() async throws {
        let process = try ChildProcess(executable: "/bin/sh",
                                       arguments: ["-c", "echo 'parent says bye' >&2; (sleep 5) & exit 0"],
                                       environment: [:], directory: nil)
        let tail = StderrTailBuffer()
        tail.drain(process.stderr)
        Task.detached { for await _ in process.stdout {} }
        _ = await process.wait()
        let clock = ContinuousClock()
        let elapsed = await clock.measure { await tail.settle() }
        #expect(elapsed < .seconds(2))
        #expect(tail.summary() == "parent says bye")
        await process.terminate(grace: .milliseconds(100))
    }
}
