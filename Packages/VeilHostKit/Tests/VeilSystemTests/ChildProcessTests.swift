import Darwin
import Foundation
import Testing
@testable import VeilSystem

@Suite struct ChildProcessTests {
    @Test func echoesStdinAndReportsExitCode() async throws {
        let process = try ChildProcess(executable: "/bin/cat", arguments: [], environment: [:], directory: nil)
        process.write(Data("hello\n".utf8))
        process.closeStdin()
        var output = Data()
        for await chunk in process.stdout { output.append(chunk) }
        #expect(String(decoding: output, as: UTF8.self) == "hello\n")
        #expect(await process.wait() == 0)
    }

    @Test func runsInItsOwnProcessGroupWithTheStampRecorded() async throws {
        let process = try ChildProcess(executable: "/bin/sleep", arguments: ["30"], environment: [:], directory: nil, pipeStdin: false)
        #expect(getpgid(process.pid) == process.pid)
        #expect(process.stamp.isAlive)
        #expect(process.stamp.startSeconds > 0)
        await process.terminate(grace: .milliseconds(100))
        #expect(process.exitStatus == 128 + SIGTERM)
        #expect(!process.stamp.isAlive)
    }

    @Test func doesNotLeakDescriptors() async throws {
        let output = try await CommandRunner.run("/bin/sh", ["-c", "ls /dev/fd | wc -l"], environment: [:])
        // stdin, stdout, stderr and the directory descriptor ls itself opens.
        #expect(Int(output.trimmedStdout)! <= 5)
    }

    @Test func commandRunnerTimesOut() async throws {
        let output = try await CommandRunner.run("/bin/sleep", ["10"], environment: [:], timeout: .milliseconds(200))
        #expect(output.timedOut)
        #expect(!output.succeeded)
    }

    @Test func inheritedOutputPipeDoesNotDropBufferedCommandOutput() async throws {
        let script = #"awk 'BEGIN{for(i=0;i<100000;i++)printf "0123456789"}'; sleep 1 &"#
        let output = try await CommandRunner.run("/bin/sh", ["-c", script], environment: [:], timeout: .seconds(5))
        #expect(output.succeeded)
        #expect(output.stdout.count == 1_000_000)
        #expect(output.stdout.hasSuffix("0123456789"))
    }

    @Test func concurrentFastLargeOutputNeverLosesTheTail() async throws {
        // Regression: the post-exit finish backstop once cancelled the read source
        // before a starved read handler drained the pipe, truncating the tail of
        // large fast output under parallel load (observed truncating `pi --list-models`).
        let script = #"awk 'BEGIN{for(i=0;i<30000;i++)printf "0123456789"}'"#
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<24 {
                group.addTask {
                    guard let output = try? await CommandRunner.run("/bin/sh", ["-c", script], environment: [:], timeout: .seconds(10)) else {
                        Issue.record("command failed to run")
                        return
                    }
                    #expect(output.succeeded)
                    #expect(output.stdout.count == 300_000)
                    #expect(output.stdout.hasSuffix("0123456789"))
                }
            }
        }
    }

    @Test func outputFinishesAfterChildExitEvenWhenAGrandchildHoldsThePipe() async throws {
        let process = try ChildProcess(executable: "/bin/sh", arguments: ["-c", "sleep 2 &"], environment: [:], directory: nil, pipeStdin: false)
        let output = Task { () -> Bool in
            for await _ in process.stdout {}
            return true
        }
        #expect(await process.wait() == 0)
        let finished = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await output.value }
            group.addTask {
                try? await Task.sleep(for: .seconds(1))
                return false
            }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        #expect(finished)
    }

    @Test func terminateKillsSurvivingGroupMembersAfterTheLeaderHasExited() async throws {
        let process = try ChildProcess(executable: "/bin/sh", arguments: ["-c", "sleep 10 & echo $!"], environment: [:], directory: nil, pipeStdin: false)
        var output = Data()
        for await chunk in process.stdout { output.append(chunk) }
        let grandchild = Int32(String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(grandchild != nil)
        #expect(await process.wait() == 0)

        await process.terminate(grace: .milliseconds(50))
        let deadline = ContinuousClock.now + .milliseconds(500)
        while kill(grandchild ?? 0, 0) == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(kill(grandchild ?? 0, 0) != 0)
    }

    @Test func workingDirectoryAndEnvironment() async throws {
        let output = try await CommandRunner.run("/bin/sh", ["-c", "pwd; echo $VEIL_X"], environment: ["VEIL_X": "42"], directory: "/private/tmp")
        #expect(output.stdout == "/private/tmp\n42\n")
    }

    @Test func staleMemberIdentityCannotAuthorizeSignallingAReusedGroup() throws {
        let current = try #require(ProcessStamp.current(pid: getpid()))
        var recycled = current
        recycled.startMicros &+= 1
        #expect(ChildProcess.verifiedSurvivors([recycled], leader: getpgrp()).isEmpty)
        #expect(ChildProcess.verifiedSurvivors([current], leader: -1).isEmpty)
        #expect(ChildProcess.verifiedSurvivors([], leader: getpgrp()).isEmpty)
    }

    @Test func reaperOnlyKillsMatchingStamps() async throws {
        let process = try ChildProcess(executable: "/bin/sleep", arguments: ["30"], environment: [:], directory: nil, pipeStdin: false)
        var wrongStart = process.stamp
        wrongStart.startMicros &+= 1
        #expect(OrphanReaper.reap([wrongStart]).isEmpty)
        #expect(process.stamp.isAlive)
        #expect(OrphanReaper.reap([process.stamp]) == [process.stamp])
        #expect(await process.wait() == 128 + SIGTERM)
    }

    @Test func spawnFailureIsReported() {
        #expect(throws: SpawnError.self) { try ChildProcess(executable: "/nonexistent/tool", arguments: [], environment: [:], directory: nil) }
    }

    @Test func locatorSearchesPathThenExtras() throws {
        #expect(ExecutableLocator.find("sh", path: "/nonexistent:/bin") == "/bin/sh")
        #expect(ExecutableLocator.find("sh", path: nil, extraDirectories: ["/bin"]) == "/bin/sh")
        #expect(ExecutableLocator.find("definitely-not-a-tool", path: "/bin:/usr/bin") == nil)
    }

    @Test func loginShellParsesMarkedEnvironment() {
        let raw = "noise\(LoginShellEnvironment.marker)PATH=/a:/b\0HOME=/Users/me\0MULTI=x=y\0\(LoginShellEnvironment.marker)trailing"
        #expect(LoginShellEnvironment.parse(raw) == ["PATH": "/a:/b", "HOME": "/Users/me", "MULTI": "x=y"])
        #expect(LoginShellEnvironment.parse("no markers") == nil)
    }

    @Test func resolvesTheRealLoginShell() async {
        let environment = await LoginShellEnvironment.resolve(base: ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()])
        #expect(environment["PATH"]?.isEmpty == false)
        #expect(environment["VEIL_ENV_PROBE"] == nil)
    }

    @Test func loopbackHTTPRejectsNegativeAndMalformedContentLength() {
        #expect(LoopbackHTTPServer.parse(Data("GET / HTTP/1.1\r\nContent-Length: -1\r\n\r\n".utf8)) == nil)
        #expect(LoopbackHTTPServer.parse(Data("GET / HTTP/1.1\r\nContent-Length: abc\r\n\r\n".utf8)) == nil)
        #expect(LoopbackHTTPServer.parse(Data("GET / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n".utf8)) == nil)
    }

    @Test func semanticVersionPreservesPrereleaseAndRejectsOverflow() {
        let beta = SemanticVersion("2.1.340-beta.1")
        #expect(beta?.description == "2.1.340-beta.1")
        #expect(beta != SemanticVersion("2.1.340"))
        #expect(SemanticVersion("999999999999999999999999.1") == nil)
    }

    @Test func concurrentWriteAndCloseStdinTerminateCleanly() async throws {
        let process = try ChildProcess(executable: "/bin/cat", arguments: [], environment: [:], directory: nil)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<8 {
                group.addTask {
                    for j in 0..<100 {
                        _ = process.write(Data("line-\(i)-\(j)\n".utf8))
                        await Task.yield()
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(for: .milliseconds(15))
                process.closeStdin()
            }
        }
        process.closeStdin()
        let code = await process.wait(timeout: .seconds(5))
        #expect(code == 0)

        let blocker = try ChildProcess(executable: "/bin/sleep", arguments: ["10"], environment: [:], directory: nil)
        let big = Data(repeating: 0x41, count: 65536)
        let started = ContinuousClock.now
        let writer = Task.detached { () -> Bool in
            for _ in 0..<32 {
                if !blocker.write(big) { return false }
            }
            return true
        }
        try await Task.sleep(for: .milliseconds(50))
        blocker.closeStdin()
        let completedAll = await writer.value
        #expect(!completedAll)
        #expect(ContinuousClock.now - started < .seconds(3))
        await blocker.terminate(grace: .milliseconds(200))
    }

    private func connectLoopback(port: UInt16) throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            let err = POSIXErrorCode(rawValue: errno) ?? .ECONNREFUSED
            Darwin.close(fd)
            throw POSIXError(err)
        }
        return fd
    }

    private func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    private func readResponsePrefix(_ fd: Int32) -> String {
        var buffer = [UInt8](repeating: 0, count: 4096)
        var out = Data()
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            out.append(contentsOf: buffer[..<n])
            if String(decoding: out, as: UTF8.self).contains("\r\n\r\n") { break }
        }
        return String(decoding: out, as: UTF8.self)
    }

    @Test func loopbackHTTPRejectsOversizedHeadersBodyAndSlowloris() async throws {
        let server = try LoopbackHTTPServer(requestReadTimeout: 0.4) { _ in
            LoopbackHTTPServer.Response(status: 200, body: Data("ok".utf8))
        }
        defer { server.stop() }

        // 1. Oversized headers -> 431
        do {
            let fd = try connectLoopback(port: server.port)
            defer { Darwin.close(fd) }
            let headerBomb = "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Big: " + String(repeating: "a", count: 70 * 1024) + "\r\n\r\n"
            _ = sendAll(fd, Data(headerBomb.utf8))
            let reply = readResponsePrefix(fd)
            #expect(reply.hasPrefix("HTTP/1.1 431"))
        }

        // 2. Oversized Content-Length -> 413
        do {
            let fd = try connectLoopback(port: server.port)
            defer { Darwin.close(fd) }
            let bigBody = "POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 40000000\r\n\r\n"
            _ = sendAll(fd, Data(bigBody.utf8))
            let reply = readResponsePrefix(fd)
            #expect(reply.hasPrefix("HTTP/1.1 413"))
        }

        // 3. Slowloris trickle exceeds requestReadTimeout across chunks
        do {
            let fd = try connectLoopback(port: server.port)
            defer { Darwin.close(fd) }
            #expect(sendAll(fd, Data("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n".utf8)))
            try await Task.sleep(for: .milliseconds(250))
            _ = sendAll(fd, Data("X-Slow: 1\r\n".utf8))
            try await Task.sleep(for: .milliseconds(350))
            var buf = [UInt8](repeating: 0, count: 64)
            let n = Darwin.read(fd, &buf, buf.count)
            #expect(n <= 0)
        }
    }
}
