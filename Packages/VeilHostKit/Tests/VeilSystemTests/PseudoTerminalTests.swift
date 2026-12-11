import Darwin
import Foundation
import Testing
@testable import VeilSystem

private func collect(_ process: PseudoTerminalProcess, until marker: String, timeout: Duration = .seconds(10)) async -> String {
    await withTaskGroup(of: String?.self) { group in
        group.addTask {
            var text = ""
            for await chunk in process.output {
                text += String(decoding: chunk, as: UTF8.self)
                if text.contains(marker) { break }
            }
            return text
        }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first ?? ""
    }
}

@Suite(.serialized) struct PseudoTerminalTests {
    @Test func programsSeeATerminalAndItsSize() async throws {
        let process = try PseudoTerminalProcess(executable: "/bin/sh", arguments: ["-c", "test -t 0 && test -t 1 && echo tty=yes; stty size; echo done"],
                                                environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"], directory: "/tmp",
                                                rows: 24, columns: 100)
        let text = await collect(process, until: "done")
        #expect(text.contains("tty=yes"))
        #expect(text.contains("24 100"))
        #expect(await process.wait() == 0)
    }

    @Test func typedInputReachesTheProgram() async throws {
        let process = try PseudoTerminalProcess(executable: "/bin/sh", arguments: ["-c", "read answer; echo \"got:$answer\"; exit 3"],
                                                environment: ["PATH": "/usr/bin:/bin"], directory: nil)
        process.write(Data("yes please\r".utf8))
        let text = await collect(process, until: "got:")
        #expect(text.contains("got:yes please"))
        #expect(await process.wait() == 3)
    }

    @Test func terminationReachesTheWholeGroupAndInheritedSignalsAreReset() async throws {
        // A grandchild in the same group, and SIGPIPE ignored here, as in veild.
        let previous = signal(SIGPIPE, SIG_IGN)
        defer { signal(SIGPIPE, previous) }
        // With SIGPIPE still ignored, `yes` would report a broken pipe instead of quietly stopping.
        let process = try PseudoTerminalProcess(executable: "/bin/sh", arguments: ["-c", "yes | head -n 1; sleep 60 & echo child=$!; wait"],
                                                environment: ["PATH": "/usr/bin:/bin"], directory: nil)
        let text = await collect(process, until: "child=")
        #expect(!text.localizedCaseInsensitiveContains("broken pipe"))
        let line = text.split(whereSeparator: \.isNewline).first { $0.contains("child=") } ?? ""
        let child = Int32(line.split(separator: "=").last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? 0
        #expect(child > 0)
        await process.terminate(grace: .milliseconds(300))
        #expect(process.exitStatus != nil)
        try await Task.sleep(for: .milliseconds(300))
        #expect(kill(child, 0) != 0, "the grandchild must be gone too")
    }

    @Test func missingExecutableFailsInTheChild() async throws {
        let process = try PseudoTerminalProcess(executable: "/definitely/not/here", arguments: [], environment: [:], directory: nil)
        #expect(await process.wait() == 127)
    }
}
