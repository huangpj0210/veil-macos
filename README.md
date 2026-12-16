<div align="center">
  <img src="./Apps/VeilMac/Resources/Team.xcassets/HomeThread.imageset/HomeThread@2x.png" width="180" alt="">
  <h1>Veil</h1>
  <p><strong>A native Mac workspace for coding agents.</strong><br>
  Run agents in parallel, step in when they need you, and review their work side by side.</p>
  <p><a href="https://github.com/veildawn/veil-macos/releases/latest"><strong>Download for macOS</strong></a> &nbsp; · &nbsp; <a href="#build-from-source">Build from source</a> &nbsp; · &nbsp; <a href="./README.zh-CN.md">简体中文</a></p>
  <sub>macOS 14+ &nbsp; / &nbsp; Apple Silicon &amp; Intel &nbsp; / &nbsp; <a href="./LICENSE">Apache 2.0</a></sub>
</div>

## One repository, two threads

Say a search page drops its filters when you reload. Ask **Codex** to fix the URL handling and **Claude Code** to write a regression test. Give each thread its own Git worktree so both agents can edit the same repository without overwriting each other’s changes.

| While they work | In Veil |
| --- | --- |
| An agent needs permission to run a command | Open **Needs You** on Home. Approve or decline, then return to the other thread. |
| The fix is ready to try | Reload the page in the thread’s Chromium browser. Choose **Take Over** to sign in privately, then **Hand Back** to resume agent access. |
| Both threads are ready for review | Open the conversations side by side, inspect each diff, then run the new test against the combined changes in the terminal. |

Track either conversation as a task on the **Board**. Its history and workspace stay with it, so you can ask for a revision right where the work happened.

## Get started

1. **Install Veil.** Open the [latest release](https://github.com/veildawn/veil-macos/releases/latest). Choose the DMG ending in `arm64` for Apple Silicon or `x86_64` for Intel. Drag Veil into Applications.
2. **Connect a CLI.** Veil detects installed agents and shows the commands for installation and sign-in. Use your existing provider account or API key.
3. **Open a project.** Add a Git repository and start a thread from Home. Choose a separate worktree for each independent change.

Already working in Claude Code or Codex? On the current main branch, you can preview local conversations and select which ones to import.

<details>
<summary><strong>Supported agents and CLI commands</strong></summary>

| Integration | Agent and executable |
| --- | --- |
| Native | Claude Code (`claude`), Codex (`codex`), ZCode (`zcode`), Pi (`pi`), OpenCode (`opencode`) |
| Agent Client Protocol | Antigravity (`agy`), Kiro (`kiro-cli`), Grok Build (`grok`), Kimi Code (`kimi`), Devin (`devin`) |

Model options, permissions and tools vary by CLI. Switch agents within a thread to hand off context while keeping the same worktree. For offline demos and tests, use the built-in Replay driver.

</details>

## What runs on your Mac

The [Mac app](./Apps/VeilMac) and [command line](./Apps/VeilCLI) connect to the same local service, [`veild`](./Apps/VeilHost), over a Unix socket. It stores conversation history and task state in SQLite. Enable **Start at Login** to keep agents running after you quit the app.

Veil launches provider CLIs directly. Those tools can send prompts, code and tool output to their providers under your account settings. Each thread’s [browser](./Apps/VeilBrowserHost) has its own session, separate from your everyday browser.

## Build from source

Use Xcode with Swift 6 and Homebrew. From the repository root, run these commands to build the Swift targets, run tests and assemble the Mac app.

```sh
brew install xcodegen cmake ninja protobuf
make build
make test
make check
make app
```

The first `make app` downloads the pinned Chromium framework, builds the browser and generates the Xcode project. Open the debug build with `open .build/xcode/Build/Products/Debug/Veil.app`.

<details>
<summary><strong>Run an isolated development host</strong></summary>

After `make build`, run `make run-host` in one terminal. It uses `/tmp/veil-dev` for data and `/tmp/veil-dev.sock` for the socket. In a second terminal at the repository root, run:

```sh
eval "$(make cli-dev)"
.build/debug/veil status
.build/debug/veil agents list --refresh
```

Client code lives in [VeilKit](./Packages/VeilKit) and host services in [VeilHostKit](./Packages/VeilHostKit). After editing the [protocol definitions](./Proto), run `make proto` and `make check`.

</details>

<details>
<summary><strong>Package a release</strong></summary>

Run [package-dmg.sh](./Scripts/package-dmg.sh) once per architecture, passing `arm64` or `x86_64` and the version without a leading `v`. Build sequentially because both targets share a staging directory.

CI produces ad-hoc builds. For distribution, set `VEIL_TEAM_ID` and run [distribute.sh](./Scripts/distribute.sh) with the same arguments on a Mac with Developer ID access. Once both apps are notarized, run [prepare-release.sh](./Scripts/prepare-release.sh) with the version. Upload all generated assets before publishing the release. Forks need their own Sparkle key pair, `SUPublicEDKey` and `GITHUB_REPOSITORY`.

</details>
