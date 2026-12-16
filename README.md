# Veil

**English** | [简体中文](./README.zh-CN.md)

**A native macOS, local-first, open-source multi-agent coding console.**

**0.1.2** · [Apple Silicon](https://github.com/veildawn/veil-macos/releases/download/v0.1.2/Veil-0.1.2-arm64.dmg) · [Intel](https://github.com/veildawn/veil-macos/releases/download/v0.1.2/Veil-0.1.2-x86_64.dmg) · [SHA256SUMS](https://github.com/veildawn/veil-macos/releases/download/v0.1.2/SHA256SUMS)

Run multiple AI coding agents in parallel from one native Mac workspace backed by a local daemon (`veild`). Built in pure Swift (`SwiftUI` + `AppKit`), with zero cloud relays, zero telemetry, and no account or subscription lock-in.

- **Platform**: macOS 14+ · Apple Silicon (`arm64`) and Intel (`x86_64`)
- **Stack**: Swift 6 · Protobuf (`VP` over Unix domain sockets) · SQLite (`GRDB`) · CEF Alloy (`CALayerHost`)
- **License**: [Apache-2.0](./LICENSE)

---

## Why Veil?

When you work with multiple coding agents side by side, existing workflows break down quickly:

- **Split attention**: Background terminals and browser tabs scatter approvals, errors, and completions across windows.
- **Locked-in sessions**: Switching from a planning model to an implementation or review model usually means starting a fresh session and losing repository context.
- **Disconnected verification**: Agents edit files, then you manually open a browser to verify—or when an agent drives a browser, you cannot see where it is clicking or cleanly take over a login prompt.
- **CLI sprawl**: Installing, authenticating, isolating accounts, and keeping 5–10 official agent CLIs updated across `PATH` and version managers is tedious.

Veil solves this with a **local host daemon (`veild`)** as the single source of truth, a native Mac desktop app (`Veil.app`), a scriptable CLI (`veil`), and an embedded agent-controlled Chromium browser (`veil-browser.app`).

---

## Core Capabilities

### From conversation to review

Start a task from Home or track an existing conversation without losing its history, workspace or edits. Follow progress on the board, resolve blockers, inspect changes and request revisions or accept the result.

### 10 Built-in Agent Adapters (+ Replay)

Veil drives **unmodified official vendor CLIs** (Bring Your Own subscriptions/keys) through native protocols where available and a unified ACP driver for ACP-compatible CLIs. Unsupported capabilities are hidden rather than faked.

| Agent | CLI Executable | Integration Protocol | Notes |
| --- | --- | --- | --- |
| **Claude Code** | `claude` | Native headless `stream-json` | Approval prompts, thinking/model options, isolated instances |
| **Codex** | `codex` | Native `codex app-server` (JSON-RPC) | Native approvals, service tiers, effort control, account usage |
| **ZCode** | `zcode` | Native `app-server` / `stream-json` | Per-instance isolation, official plans & custom providers |
| **Pi** | `pi` | Native `pi --mode rpc` | Multi-provider auth & streaming RPC |
| **OpenCode** | `opencode` | Native `opencode serve` (HTTP + SSE) | Provider catalog, streaming events & usage |
| **Antigravity** | `agy` | ACP (`agy acp`) | Model families, thought levels, dynamic modes |
| **Kiro** | `kiro-cli` | ACP (`kiro-cli acp`) | Passive model catalog & `whoami` auth checks |
| **Grok Build** | `grok` | ACP (`grok agent stdio`) | Native MCP & image input support |
| **Kimi Code** | `kimi` | ACP | Multi-region login variants & catalog harvesting |
| **Devin** | `devin` | ACP | In-process execution mode support |
| **Replay** | `replay` | Built-in synthetic driver | Offline deterministic playback for testing and demos |

### Daemon-First Local Architecture (`veild`)

- **Local host**: Veil starts `veild` on demand. Enable Start at Login to keep agents running after you quit Veil. Without that option, quitting stops the session host.
- **Single protocol (`VP`)**: Both `Veil.app` and the `veil` CLI connect to `veild` over a local Unix domain socket (`0700` directory + peer UID verification) using Protobuf framing.
- **Event-sourced state**: Commands pass through a pure, I/O-free `decide` function, committing events, projections, and pending side effects atomically inside SQLite (`GRDB`) for crash recovery and resumable streams.

### Parallel Workflows & Attention Routing

- **Git worktree isolation**: Spin up parallel threads in the same repository—each in its own isolated `git worktree`—or run scratch threads that can be promoted to projects in place.
- **Unified attention inbox & Kanban board**: Threads requiring approvals, questions, or handoffs surface in **Needs You**, on the **Board**, and via actionable macOS notifications. Acting on a request clears it everywhere at once.
- **Split-pane conversations**: Monitor or interact with two threads side by side in the same window.
- **Unified 4-tier runtime modes**: `Supervised`, `Auto-Accept Edits`, `Auto`, and `Full Access`, mapped honestly to each provider's native capabilities with explicit fallback disclosure.
- **Seamless mid-thread switching**: Switch agents or models mid-conversation without losing your thread or worktree; Veil performs context handoff and resumes native sessions when returning.

### Embedded Agent-Controlled Browser (`veil-browser.app`)

Built on CEF (Chromium Embedded Framework) Alloy with zero-copy `CALayerHost` surface compositing into the Mac inspector panel:

- **Per-thread task spaces**: Browser sessions are isolated per thread—never importing personal browser cookies or exposing your daily tabs.
- **Semantic snapshots & locators**: Agents inspect structured page snapshots and target elements reliably instead of relying on fragile coordinates alone.
- **Non-intrusive viewer overlays**: Agent cursors, highlights, and control-state glows are rendered in the native Mac viewer overlay via Core Animation (`30 fps`), never injected into the target DOM or video frames.
- **Human takeover & handback**: When an agent hits a login screen, payment flow, or anti-bot gate, click **Take Over**—the agent is hard-stopped from reading snapshots, screenshots, or console/network logs until you click **Hand Back**.
- **Annotations & recording**: Capture annotated element chips directly into the composer and record browser sessions.

### Full Native Mac Workspace

- **Metal-accelerated PTY terminal**: Built-in `CVeilPTY` pseudo-terminal rendered directly with Metal shaders and a glyph atlas.
- **Files, Diff & Checkpoints**: Workspace file browser, lightweight text editing, image previews, inline Diff review panels, and hidden Git ref checkpoints for safe rollback.
- **MCP Hub**: Manage external MCP servers (stdio/HTTP, JSON import, compatibility catalog) alongside Veil's built-in host MCP tools (`veil_thread_read`, `veil_wait_start`, `veil_task_*`, `veil_schedule_*`, `veil_share`, `veil_secret_exec`, and browser control tools).
- **Scheduled Tasks & Multi-Account Isolation**: Run recurring or one-shot automated thread prompts, isolate multiple CLI instances/accounts per driver, and view local subscription/API usage.
- **Guided Onboarding & Toolchain Updates**: Auto-detects CLIs on your login `PATH`, displays full official install/login/update commands before execution, and respects Homebrew/npm/version-manager ownership boundaries.
- **Bilingual UI**: Full English and Simplified Chinese localization (`2,400+` string catalog keys verified by CI checks).

---

## Architecture & Repository Layout

```
+-------------------------------- Mac (Host) ---------------------------------+
|                                                                             |
|   Veil.app (SwiftUI + AppKit)                  veil CLI                     |
|   Windows · Menu Bar · Inspector               Scriptable VP client         |
|               |                                  |                          |
|               +------ VP over Unix socket -------+                          |
|                                 |                                           |
|   +----------------------- veild (LaunchAgent) ------------------------+    |
|   |  RPC Gateway · Command Processor · SQLite Event Store (GRDB)       |    |
|   |  Provider Adapters · Toolchain · Workspace (Git / Worktree / PTY)  |    |
|   |  Host MCP Server · Scheduler · Attention Router · Surface Service  |    |
|   +------+-------------------------------------+-----------------------+    |
|          | stdio / HTTP+SSE                    | Local IPC / CALayerHost    |
|          v                                     v                            |
|   Official Agent CLIs                    veil-browser.app (CEF Alloy)       |
|   (10 built-in drivers + replay)                                            |
+-----------------------------------------------------------------------------+
```

### Repository Structure

| Path | Description |
| --- | --- |
| `Apps/VeilMac` | Native macOS application (`SwiftUI` + `AppKit`); depends only on `VeilKit` |
| `Apps/VeilHost` | `veild` background daemon entrypoint (`LaunchAgent`) |
| `Apps/VeilCLI` | `veil` command-line client |
| `Apps/VeilBrowserHost` | C++/Objective-C++ CEF Alloy browser kernel (`veil-browser.app`) |
| `Packages/VeilKit` | Shared client package: `VeilProtocol`, `VeilTransport`, `VeilClientRuntime`, `VeilUI`, `VeilMedia` |
| `Packages/VeilHostKit` | Host-only package: `VeilEngine`, `VeilProviders`, `VeilWorkspace`, `VeilToolchain`, `VeilSurfaces`, `VeilHostServices`, `VeilSystem`, `CVeilPTY` |
| `Proto/` | Protobuf definitions for the Veil Protocol (`VP`) |
| `Scripts/` | Build & verification scripts (`build-browser.sh`, `check-architecture.sh`, `check-i18n.py`, `check-proto.sh`, `gen-proto.sh`) |
| `docs/` | Detailed [requirements](./docs/01-requirements.md), [architecture](./docs/02-architecture.md), and [browser control layer](./docs/03-browser-agent-layer.md) specifications |

---

## Installing Veil

Choose `arm64` for Apple Silicon or `x86_64` for Intel on [GitHub Releases](https://github.com/veildawn/veil-macos/releases). Open the DMG and drag Veil into Applications.

After installing 0.1.2, choose **Veil → Check for Updates**. Veil checks GitHub Releases on demand. Sparkle verifies the signed feed and offers a delta when available, falling back to the full DMG if needed. Finish active tasks before installing. Veil and its enabled background service will restart.

## Building from Source

### Prerequisites

- **macOS 14+** on **Apple Silicon or Intel**
- **Xcode** with **Swift 6** toolchain
- **Homebrew tools** (for building the full Mac app bundle and browser kernel):

```bash
brew install xcodegen cmake ninja
```

*(If you modify `.proto` files under `Proto/`, install `protobuf` and `swift-protobuf` as well.)*

### Quick Start

Build and test the Swift packages, daemon, and CLI:

```bash
make build   # Builds VeilKit, VeilHostKit, veild, and veil
make test    # Runs VeilKit and VeilHostKit test suites
make check   # Verifies architecture boundaries, i18n keys, and Protobuf freshness
```

Build the embedded CEF browser kernel and full `Veil.app` bundle:

```bash
make browser # Downloads SHA-256-verified CEF binary for the host architecture and builds .build/browser/veil-browser.app
make app     # Generates Veil.xcodeproj via XcodeGen and builds Veil.app
```

Run an isolated development daemon without touching `~/.veil`:

```bash
make run-host
# In another terminal:
eval "$(make cli-dev)"
.build/debug/veil status
```

### `veil` CLI Overview

The `veil` CLI shares the same local protocol (`VP`) as `Veil.app`:

```bash
veil status                                   # Host status, running threads, and agent states
veil agents list --refresh                    # Probe installed CLIs, versions, and models
veil project add .                            # Register the current directory as a Veil project
veil thread start --worktree "Fix auth tests" # Start an isolated worktree thread
veil doctor                                   # Run host & environment diagnostics
```

Run `veil --help` for the full command list (`approve`, `deny`, `git`, `workspace`, `wait`, `window`, `share`, `task`, `schedule`, `secret`).

---

### Packaging and releases

Run `Scripts/package-dmg.sh arm64 0.1.2` or `Scripts/package-dmg.sh x86_64 0.1.2` in separate checkouts or one at a time. Both use the same generated project and browser staging directory. Output goes to `dist/`.

CI produces ad-hoc test artifacts only. For public distribution, use a Mac signed in to Xcode with cloud-managed Developer ID access. Set `VEIL_TEAM_ID` to your Apple team and run `Scripts/distribute.sh arm64 0.1.2` and `Scripts/distribute.sh x86_64 0.1.2` after building. If notarization is still pending, repeat the command with `export` as the third argument.

Run `Scripts/prepare-release.sh 0.1.2` to verify both notarized apps, generate signed Sparkle feeds and build deltas from the previous stable release when available. Attach every file from the printed directory to the same GitHub Release tagged `v0.1.2`. Publish it as latest only after all assets have uploaded. Keep the matching Ed25519 key in `~/.config/veil-release/ed25519` outside Git and back it up securely. Forks must set their own `SUPublicEDKey` in `project.yml` and build with `GITHUB_REPOSITORY=owner/repo`.

## Design Principles & Compliance

- **Purely local & zero telemetry**: Conversations, terminal output, browser task spaces, and credentials never leave your machine through Veil.
- **Unmodified official CLIs**: Veil invokes official vendor binaries directly and presents full install/update commands before execution.
- **No credential custody**: Veil never copies, relays, resells, or proxies provider tokens, and never performs automated multi-account rotation.
- **Strict human-in-the-loop gates**: No raw CDP exposure to agents, no anti-bot bypasses, and hard agent cutoffs whenever a human takes over a live surface.

---

## Orchestration and devices

Configure role presets in Workflow settings. In a Git thread, use the team menu or the Pipelines inspector to start a gated run. Review the isolated changes before applying them to the parent workspace.

The Devices inspector offers low-rate previews through Xcode and Android SDK tools. Only simulators started by Veil and explicitly shared with a thread can be used by an agent. Streaming video, iOS gesture input and agent access to physical devices remain open.

[Setup, validation and remaining milestones](./docs/04-orchestration.en.md) · [简体中文](./docs/04-orchestration.md)

---

## Documentation

- [Design Docs Index](./docs/README.md)
- [Requirements Specification](./docs/01-requirements.md)
- [Technical Architecture](./docs/02-architecture.md)
- [Browser Agent Control Layer](./docs/03-browser-agent-layer.md)

---

## License

Licensed under the [Apache License, Version 2.0](./LICENSE).
