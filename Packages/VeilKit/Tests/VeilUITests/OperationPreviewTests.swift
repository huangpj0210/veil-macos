import Testing
import VeilProtocol
import VeilUI

@Suite struct OperationPreviewTests {
    private func commandItem(
        id: String = "cmd-1",
        command: String,
        output: String = "",
        status: VPItemStatus = .completed,
        exitCode: Int32? = 0
    ) -> VPItem {
        .with {
            $0.id = id
            $0.turnID = "turn-1"
            $0.kind = .command
            $0.status = status
            $0.command = .with {
                $0.command = command
                $0.outputSummary = output
                if let exitCode {
                    $0.exitCode = exitCode
                }
            }
        }
    }

    // MARK: - Git Positive Cases

    @Test func gitStatusWithDashCExtractsBranchAndChangeCounts() throws {
        let cleanItem = commandItem(
            id: "git-status-clean",
            command: "git -C /Users/demo/private-repo status -sb",
            output: "## main\n"
        )
        let clean = try #require(OperationPreview(item: cleanItem))
        #expect(clean.id == "git-status-clean")
        #expect(clean.family == "Git")
        #expect(clean.action == "status")
        #expect(clean.headline == "main · clean")
        #expect(clean.details.isEmpty)
        #expect(!clean.failed)
        #expect(!clean.running)
        #expect(clean.revision == nil)
        #expect(!clean.headline.contains("private-repo"))

        let dirtyItem = commandItem(
            id: "git-status-dirty",
            command: "git -C /Users/demo/private-repo status -sb",
            output: """
            ## feature/auth...origin/feature/auth [ahead 2, behind 1]
            M  Sources/A.swift
             M Sources/B.swift
            ?? Sources/C.swift
            """
        )
        let dirty = try #require(OperationPreview(item: dirtyItem))
        #expect(dirty.family == "Git")
        #expect(dirty.action == "status")
        #expect(dirty.headline == "feature/auth · 3 changed")
        #expect(dirty.details == ["ahead 2, behind 1", "1 staged", "1 modified", "1 untracked"])
        #expect(!dirty.failed)
        #expect(!dirty.running)
        #expect(dirty == OperationPreview(item: dirtyItem))
    }

    @Test func gitLogOnelineAndShellWrapperExtractRevisionAndSummaries() throws {
        let multiItem = commandItem(
            id: "git-log-multi",
            command: #"/bin/zsh -lc 'git -C "/tmp/my repo" log --oneline -n 3'"#,
            output: """
            a1b2c3d feat: add operation preview
            9f8e7d6 fix: reject compound commands
            0123456 chore: add unit tests
            """
        )
        let multi = try #require(OperationPreview(item: multiItem))
        #expect(multi.family == "Git")
        #expect(multi.action == "log")
        #expect(multi.revision == "a1b2c3d")
        #expect(multi.headline == "3 commits · a1b2c3d feat: add operation preview")
        #expect(multi.details == [
            "a1b2c3d feat: add operation preview",
            "9f8e7d6 fix: reject compound commands",
            "0123456 chore: add unit tests",
        ])
        #expect(!multi.failed)

        let singleItem = commandItem(
            command: "GIT_PAGER=cat git log --oneline -n 1",
            output: "9f8e7d6 fix: handle detached HEAD"
        )
        let single = try #require(OperationPreview(item: singleItem))
        #expect(single.revision == "9f8e7d6")
        #expect(single.headline == "9f8e7d6 fix: handle detached HEAD")
        #expect(single.details.isEmpty)
    }

    @Test func gitCommitBranchSwitchDiffAndMergeHandleCommonOutputs() throws {
        let commitItem = commandItem(
            command: #"git commit -m "internal arg should not leak""#,
            output: """
            [main 4f5a6b7] Implement Git and Docker preview
             2 files changed, 14 insertions(+), 3 deletions(-)
            """
        )
        let commit = try #require(OperationPreview(item: commitItem))
        #expect(commit.action == "commit")
        #expect(commit.revision == "4f5a6b7")
        #expect(commit.headline == "main · 4f5a6b7 Implement Git and Docker preview")
        #expect(commit.details == ["2 files changed, 14 insertions(+), 3 deletions(-)"])
        #expect(!commit.headline.contains("internal arg"))

        let branchItem = commandItem(
            command: "git branch",
            output: """
              develop
            * main
              release/1.0
            """
        )
        let branch = try #require(OperationPreview(item: branchItem))
        #expect(branch.action == "branch")
        #expect(branch.headline == "main · 3 branches")
        #expect(branch.details == ["develop", "* main", "release/1.0"])

        let deletedBranch = try #require(OperationPreview(item: commandItem(
            command: "git branch -d old-feat",
            output: "Deleted branch old-feat (was 1234567)."
        )))
        #expect(deletedBranch.revision == "1234567")
        #expect(deletedBranch.headline == "Deleted branch old-feat (was 1234567).")

        let switched = try #require(OperationPreview(item: commandItem(
            command: "git switch -c feat/cards",
            output: "Switched to a new branch 'feat/cards'"
        )))
        #expect(switched.action == "switch")
        #expect(switched.headline == "Switched to new branch feat/cards")

        let diffStat = try #require(OperationPreview(item: commandItem(
            command: "git diff --stat",
            output: """
             Sources/OperationPreview.swift | 12 ++++++------
             Tests/OperationPreviewTests.swift | 4 ++--
             2 files changed, 8 insertions(+), 8 deletions(-)
            """
        )))
        #expect(diffStat.action == "diff")
        #expect(diffStat.headline == "2 files changed, 8 insertions(+), 8 deletions(-)")
        #expect(diffStat.details.count == 2)

        let rawDiff = try #require(OperationPreview(item: commandItem(
            command: "git diff",
            output: """
            diff --git a/Sources/Config.swift b/Sources/Config.swift
            --- a/Sources/Config.swift
            +++ b/Sources/Config.swift
            @@ -1 +1 @@
            +let token = "ghp_superSecretLeakValue12345"
            """
        )))
        #expect(rawDiff.headline == "1 file changed, +1 -0")
        #expect(rawDiff.details == ["Sources/Config.swift"])
        #expect(!rawDiff.headline.contains("superSecretLeakValue"))
        #expect(!rawDiff.details.joined().contains("superSecretLeakValue"))

        let ffMerge = try #require(OperationPreview(item: commandItem(
            command: "git merge origin/main",
            output: """
            Updating a1b2c3d..9f8e7d6
            Fast-forward
             1 file changed, 3 insertions(+)
            """
        )))
        #expect(ffMerge.action == "merge")
        #expect(ffMerge.revision == "9f8e7d6")
        #expect(!ffMerge.failed)
        #expect(ffMerge.headline == "Fast-forward · 1 file changed, 3 insertions(+)")
    }

    @Test func gitMergeConflictPushPullFetchAndRedaction() throws {
        let conflictItem = commandItem(
            command: "git merge feature/conflict",
            output: """
            Auto-merging Sources/App.swift
            CONFLICT (content): Merge conflict in Sources/App.swift
            CONFLICT (add/add): Merge conflict in Sources/Router.swift
            Automatic merge failed; fix conflicts and then commit the result.
            """,
            status: .completed,
            exitCode: nil
        )
        let conflict = try #require(OperationPreview(item: conflictItem))
        #expect(conflict.action == "merge")
        #expect(conflict.failed)
        #expect(conflict.headline == "Merge conflict · 2 files")
        #expect(conflict.details == ["Sources/App.swift", "Sources/Router.swift"])

        let pushOk = try #require(OperationPreview(item: commandItem(
            command: "git push origin main",
            output: """
            To github.com:org/repo.git
               a1b2c3d..9f8e7d6  main -> main
            """
        )))
        #expect(pushOk.action == "push")
        #expect(!pushOk.failed)
        #expect(pushOk.revision == "9f8e7d6")
        #expect(pushOk.headline == "Pushed main -> main")

        let pushRejected = try #require(OperationPreview(item: commandItem(
            command: #"git -c http.extraheader="Authorization: Bearer ghp_cliSecret987654321" push origin main"#,
            output: """
            To https://user:ghp_urlSecret987654321@github.com/org/repo.git
             ! [rejected]        main -> main (non-fast-forward)
            error: failed to push some refs to 'https://user:ghp_urlSecret987654321@github.com/org/repo.git'
            """,
            status: .failed,
            exitCode: 1
        )))
        #expect(pushRejected.failed)
        #expect(pushRejected.headline.contains("Push rejected"))
        #expect(!pushRejected.headline.contains("ghp_"))
        #expect(!pushRejected.details.joined().contains("ghp_urlSecret987654321"))
        #expect(!pushRejected.details.joined().contains("ghp_cliSecret987654321"))
        #expect(pushRejected.details.contains { $0.contains("https://github.com/org/repo.git") })

        let pullUpToDate = try #require(OperationPreview(item: commandItem(
            command: "git pull",
            output: "Already up to date."
        )))
        #expect(pullUpToDate.action == "pull")
        #expect(pullUpToDate.headline == "Already up to date")

        let fetched = try #require(OperationPreview(item: commandItem(
            command: "git fetch origin",
            output: """
            From github.com:org/repo
               a1b2c3d..9f8e7d6  main       -> origin/main
             * [new branch]      feat       -> origin/feat
            """
        )))
        #expect(fetched.action == "fetch")
        #expect(fetched.revision == "9f8e7d6")
        #expect(fetched.headline == "Fetched 2 refs")
    }

    // MARK: - Docker Positive Cases

    @Test func dockerPSImagesBuildRunAndVersionParseSafely() throws {
        let psItem = commandItem(
            command: "docker ps -a",
            output: """
            CONTAINER ID   IMAGE          COMMAND                     CREATED         STATUS         PORTS                  NAMES
            a1b2c3d4e5f6   nginx:alpine   "/entrypoint --token=xyz"   2 hours ago     Up 2 hours     0.0.0.0:8080->80/tcp   web
            f6e5d4c3b2a1   redis:7        "redis-server --pass=abc"   5 minutes ago   Exited (0)                            cache
            """
        )
        let ps = try #require(OperationPreview(item: psItem))
        #expect(ps.family == "Docker")
        #expect(ps.action == "ps")
        #expect(!ps.failed)
        #expect(ps.revision == nil)
        #expect(ps.headline == "2 containers · 1 running")
        #expect(ps.details == [
            "web · nginx:alpine · Up 2 hours",
            "cache · redis:7 · Exited (0)",
        ])
        #expect(!ps.details.joined().contains("--token"))
        #expect(!ps.details.joined().contains("--pass"))

        let images = try #require(OperationPreview(item: commandItem(
            command: "docker images",
            output: """
            REPOSITORY   TAG      IMAGE ID       CREATED       SIZE
            nginx        alpine   a1b2c3d4e5f6   2 weeks ago   43.2MB
            postgres     16       f6e5d4c3b2a1   3 weeks ago   412MB
            """
        )))
        #expect(images.action == "images")
        #expect(images.headline == "2 images")
        #expect(images.details == ["nginx:alpine · 43.2MB", "postgres:16 · 412MB"])

        let build = try #require(OperationPreview(item: commandItem(
            command: "docker build --build-arg NPM_TOKEN=supersecret123 -t myapp:latest .",
            output: """
            #1 [internal] load build definition from Dockerfile
            #8 exporting to image
            #8 writing image sha256:abcdef1234567890abcdef1234567890 done
            #8 naming to docker.io/library/myapp:latest done
            """
        )))
        #expect(build.action == "build")
        #expect(build.headline == "Built myapp:latest")
        #expect(build.details == ["sha256:abcdef123456"])
        #expect(!build.headline.contains("supersecret123"))
        #expect(!build.details.joined().contains("NPM_TOKEN"))

        let runDetached = try #require(OperationPreview(item: commandItem(
            command: "docker run -d -e SECRET_TOKEN=topsecret999 -p 8080:80 nginx:alpine",
            output: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )))
        #expect(runDetached.action == "run")
        #expect(runDetached.headline == "Started container e3b0c44298fc")
        #expect(runDetached.details.isEmpty)
        #expect(!runDetached.headline.contains("topsecret999"))

        let runAttached = try #require(OperationPreview(item: commandItem(
            command: "docker run --rm -e API_KEY=secret42 alpine env",
            output: "API_KEY=secret42\nPATH=/usr/bin\n"
        )))
        #expect(runAttached.headline == "Container run completed · 2 lines")
        #expect(runAttached.details.isEmpty)
        #expect(!runAttached.headline.contains("secret42"))

        let version = try #require(OperationPreview(item: commandItem(
            command: "docker --version",
            output: "Docker version 27.3.1, build ce12230"
        )))
        #expect(version.family == "Docker")
        #expect(version.action == "version")
        #expect(version.headline == "Docker version 27.3.1, build ce12230")
    }

    @Test func dockerComposeAndLegacyDockerComposeParseCleanly() throws {
        let composePS = try #require(OperationPreview(item: commandItem(
            command: "docker compose -f compose.prod.yml ps",
            output: """
            NAME        IMAGE          COMMAND                  SERVICE   CREATED       STATUS       PORTS
            app-web-1   nginx:alpine   "/docker-entrypoint.…"   web       2 hours ago   Up 2 hours   0.0.0.0:8080->80/tcp
            app-db-1    postgres:16    "docker-entrypoint.s…"   db        2 hours ago   Up 2 hours
            """
        )))
        #expect(composePS.family == "Docker")
        #expect(composePS.action == "compose ps")
        #expect(composePS.headline == "2 containers running")
        #expect(composePS.details == [
            "app-web-1 · nginx:alpine · Up 2 hours",
            "app-db-1 · postgres:16 · Up 2 hours",
        ])

        let legacyUp = try #require(OperationPreview(item: commandItem(
            command: "docker-compose -p demo up -d",
            output: """
            [+] Running 2/2
             ✔ Container demo-db-1   Started   0.4s
             ✔ Container demo-web-1  Started   0.5s
            """
        )))
        #expect(legacyUp.family == "Docker")
        #expect(legacyUp.action == "compose up")
        #expect(legacyUp.headline == "Started 2 containers")
        #expect(legacyUp.details == [
            "Container demo-db-1 · Started",
            "Container demo-web-1 · Started",
        ])

        let legacyVersion = try #require(OperationPreview(item: commandItem(
            command: "docker-compose --version",
            output: "Docker Compose version v2.29.7"
        )))
        #expect(legacyVersion.action == "compose version")
        #expect(legacyVersion.headline == "Docker Compose version v2.29.7")
    }

    // MARK: - Security & Sensitive Output Suppression

    @Test func sensitiveCommandsNeverLeakLogsInspectOrConfigOutput() throws {
        let logs = try #require(OperationPreview(item: commandItem(
            command: "docker logs --tail 200 secret-service",
            output: """
            2026-12-15T10:00:01Z INFO Authorization: Bearer sk-live-secret99999999
            2026-12-15T10:00:02Z ERROR: DATABASE_URL=postgres://admin:hunter2@db:5432/prod
            """,
            status: .completed,
            exitCode: nil
        )))
        #expect(logs.action == "logs")
        #expect(!logs.failed)
        #expect(logs.headline == "Logs captured · 2 lines")
        #expect(logs.details.isEmpty)
        #expect(!logs.headline.contains("secret-service"))
        #expect(!logs.headline.contains("hunter2"))
        #expect(!logs.headline.contains("sk-live"))

        let failedLogs = try #require(OperationPreview(item: commandItem(
            command: "docker compose logs api",
            output: "ERROR: SECRET_KEY=hunter2 failed to boot",
            status: .failed,
            exitCode: 1
        )))
        #expect(failedLogs.failed)
        #expect(failedLogs.headline == "Docker compose logs failed (exit 1)")
        #expect(!failedLogs.headline.contains("hunter2"))
        #expect(!failedLogs.details.joined().contains("hunter2"))

        let inspect = try #require(OperationPreview(item: commandItem(
            command: "docker inspect api-container",
            output: """
            [{"Id":"a1b2c3","Config":{"Env":["API_SECRET=topSecretValue","JWT_KEY=myjwt"]}}]
            """
        )))
        #expect(inspect.action == "inspect")
        #expect(inspect.headline == "Inspect output captured")
        #expect(inspect.details.isEmpty)
        #expect(!inspect.headline.contains("topSecretValue"))
        #expect(!inspect.headline.contains("api-container"))

        let gitConfig = try #require(OperationPreview(item: commandItem(
            command: "git config --list",
            output: "http.extraheader=Authorization: Bearer ghp_configSecret123456"
        )))
        #expect(gitConfig.action == "config")
        #expect(gitConfig.headline == "Git config completed")
        #expect(gitConfig.details.isEmpty)
    }

    // MARK: - Failure, Daemon Unreachable, and Running Semantics

    @Test func failuresAndDockerDaemonUnreachableAreNeverMarkedSucceeded() throws {
        let daemonDown = try #require(OperationPreview(item: commandItem(
            command: "docker ps",
            output: "Cannot connect to the Docker daemon at unix:///Users/alice/.docker/run/docker.sock. Is the docker daemon running?",
            status: .completed,
            exitCode: nil
        )))
        #expect(daemonDown.failed)
        #expect(!daemonDown.running)
        #expect(daemonDown.headline == "Docker daemon unreachable")
        #expect(daemonDown.details == ["Cannot connect to the Docker daemon"])
        #expect(!daemonDown.details.joined().contains("/Users/alice"))

        let nonZeroCompleted = try #require(OperationPreview(item: commandItem(
            command: "git status -sb",
            output: "## main",
            status: .completed,
            exitCode: 1
        )))
        #expect(nonZeroCompleted.failed)
        #expect(!nonZeroCompleted.headline.contains("clean"))

        let failedZeroExit = try #require(OperationPreview(item: commandItem(
            command: "docker ps",
            output: "CONTAINER ID   IMAGE   STATUS\na1b2c3d4e5f6   nginx   Up 1m",
            status: .failed,
            exitCode: 0
        )))
        #expect(failedZeroExit.failed)
        #expect(!failedZeroExit.headline.contains("running"))

        let buildFailed = try #require(OperationPreview(item: commandItem(
            command: "docker build .",
            output: """
            #6 [3/4] RUN swift build
            #6 ERROR: process "/bin/sh -c swift build" did not complete successfully: exit code: 1
            ------
            ERROR: failed to solve: process "/bin/sh -c swift build" did not complete successfully: exit code: 1
            """,
            status: .failed,
            exitCode: 1
        )))
        #expect(buildFailed.failed)
        #expect(buildFailed.headline.hasPrefix("Build failed · "))

        let declined = try #require(OperationPreview(item: commandItem(
            command: "git push origin main",
            status: .declined,
            exitCode: nil
        )))
        #expect(declined.failed)
        #expect(!declined.running)
        #expect(declined.headline == "Git push declined")

        let running = try #require(OperationPreview(item: commandItem(
            command: "docker compose up -d",
            output: "partial secret=123",
            status: .inProgress,
            exitCode: nil
        )))
        #expect(running.running)
        #expect(!running.failed)
        #expect(running.headline == "Running docker compose up")
        #expect(running.details.isEmpty)
    }

    // MARK: - Negative / Rejection Cases

    @Test func rejectsNonCommandItemsPlainTextCompoundCommandsAndFalseMatches() {
        let nonCommands: [VPItem] = [
            .with { $0.id = "m1"; $0.kind = .assistantMessage; $0.status = .completed; $0.text = "git status -sb" },
            .with { $0.id = "m2"; $0.kind = .userMessage; $0.status = .completed; $0.text = "docker compose ps" },
            .with {
                $0.id = "t1"; $0.kind = .toolCall; $0.status = .completed
                $0.toolCall = .with { $0.tool = "git"; $0.argumentsSummary = "status -sb" }
            },
            .with { $0.id = "r1"; $0.kind = .reasoning; $0.status = .completed; $0.text = "docker ps" },
        ]
        for item in nonCommands {
            #expect(OperationPreview(item: item) == nil)
        }

        let rejectedCommands = [
            "",
            "   ",
            #"echo "git status""#,
            #"rg "docker compose" README.md"#,
            "cat .gitignore",
            "swift test --filter GitTests",
            "gitk",
            "dockerd",
            "dockerfile-lint Dockerfile",
            "git",
            "docker",
            "docker compose",
            "git --help",
            "docker --help",
            "git status && npm test",
            "echo ok && git status",
            "git log --oneline | grep secret",
            "docker ps; whoami",
            "git status || true",
            "git diff > patch.txt",
            #"/bin/zsh -lc "git status && docker ps""#,
            "git status\ndocker ps",
            #"git commit -m "$(cat /etc/passwd)""#,
            #"git commit -m "unclosed quote"#,
        ]
        for cmd in rejectedCommands {
            #expect(OperationPreview(item: commandItem(command: cmd)) == nil, "Expected nil for: \(cmd)")
        }
    }
}
