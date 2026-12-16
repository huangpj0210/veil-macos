# Workflows, workspaces and devices

[简体中文](./04-orchestration.md)

Veil runs on your Mac. The app and CLI use the same local host. Availability depends on the capabilities advertised by that host and by each installed CLI. The [requirements](./01-requirements.md) give the identifiers used below.

## Start a workflow in a Git project

1. Open Workflow settings and choose a balanced, budget or quality preset. Review the primary model, role assignments, reasoning effort, permission ceilings and workspace choices. Only ready instances are recommended. Read-only roles require native read-only support.
2. Save and activate your preset. New threads default to direct execution. Switch a new thread to orchestration to let its primary model delegate work. The primary must support the selected mode, external MCP and the built-in task tools. Testing a role sends a real supervised turn and may use quota.
3. Choose a role or model with `@` to route just one turn. This uses the current workspace. To isolate coding work, delegate to a worktree role or start a worktree thread. Press ⌘↩ to start in the background and retain the workspace choice for your next draft.
4. Use the team menu to inspect children, overrides and usage. Child requests identify their source. Stopping the parent also stops its delegated work. Returned results are treated as untrusted context and delivered once.
5. Review changes in the child thread. Applying the reviewed snapshot requires confirmation. Veil saves a recovery checkpoint and preserves the parent's index. If files conflict or the reviewed revision changes, review again. Applying a patch leaves committing, pushing and publishing up to you.

The CLI supports these flows. Replace `$THREAD_ID` with an existing thread ID.

```sh
veil thread start --orchestrated "Ask the explorer to trace the request, then delegate the fix to the coder"
veil thread start --role review "Check error handling in this project"
veil thread send --role verify "$THREAD_ID" "Verify the fix and list any failures"
```

### Role settings

The built-in roles are `explore`, `plan`, `code`, `review`, `verify`, `docs` and `utility`. The recommended preset makes exploration, planning and review read-only. Coding uses a separate worktree. Verification and documentation can share the parent workspace, including write access when permitted. The utility role generates text without tools.

The host applies the global preset, then the project's `.veil/orchestrator.json`, then thread overrides. The project file contains one `OrchestratorProfile`. A role with the same ID replaces that entire role. This example limits delegation while retaining your own model choices.

```json
{
  "maxDepth": 2,
  "maxFanout": 3,
  "maxSeconds": 900,
  "maxTokens": "100000"
}
```

Copy model references from an exported preset. Match each `instanceId` to the account instance on the current Mac. Keep credentials and environment variables out of this file. Use a regular file. The host rejects symlinks, invalid limits, duplicate roles and automatic fallback across accounts of the same driver.

- Each role tries only its configured candidates in order. If they are exhausted, using an eligible primary for delegation requires confirmation. An unavailable one-turn route reports an error.
- The parent and role both limit child permissions. Token budgets depend on timely usage reports from the provider. Delayed or missing reports can allow a turn to exceed its budget.
- A side conversation starts supervised in a temporary workspace. Bringing it back adds a reference to the draft. You decide when to send it.
- Titles and completion summaries use on-device generation when available and excerpts otherwise. You can disable them or explicitly use the global utility role. The latter sends abbreviated task text to the chosen official CLI and may use quota.
- The compaction window setting appears only for supported instances. Claude uses the [documented environment variable](https://code.claude.com/docs/en/env-vars) `CLAUDE_CODE_AUTO_COMPACT_WINDOW`. Leave it blank to keep the CLI default.

## Pipelines and integration

Open Pipelines from an idle Git thread. Choose stage models, reviewers, a loop limit and a verification method.

| Template | Usual sequence |
| --- | --- |
| Plan and implement | Plan → approve the plan → code → review → verify → approve delivery |
| Cross-review | Code → review with another model → approve delivery |
| Bug fix | Reproduce → fix → regression check → approve delivery |

Each run has an isolated worktree. A stage reports through `veil_stage_report` in its own session. Parallel reviewers must agree. A missing report prompts one reminder before the run pauses. Completed reports survive a host restart. Interrupted commands require confirmation before retrying. Approving delivery and applying changes to the parent are separate actions.

A project can define actions and verification in `.veil/project.json`. Adjust these examples to the targets available in your project.

```json
{
  "worktree": { "copyFiles": ["config.local.example"], "cloneDirs": [".cache/deps"] },
  "actions": [{ "id": "check", "name": "Check", "command": "make check" }],
  "verify": "make test",
  "device": { "access": "ask" }
}
```

Trust an ordinary worktree setup script in project settings after reviewing its contents. Changes invalidate that trust. Delegated worktrees start from the parent's current checkpoint and skip ordinary setup scripts and environment copying. Review verification commands before running them in the host terminal.

The integration queue works with clean, committed worktrees. Confirm the baseline, branch heads, order and verification command. The queue rebases and verifies each branch before a local fast-forward or an explicitly requested draft PR. A failure stops the queue. Automatic cleanup is off by default. It applies only to merged, clean, Veil-owned worktrees on completed or archived threads and preserves worktrees with ignored files.

## Floating viewers and annotations

Pop a browser page or connected device out of the inspector. Close the floating window or choose Return to Inspector to dock the viewer. Closing a viewer leaves the page, device and control grant intact. Browser settings can show agent-requested pages in a floating window without taking keyboard focus.

Choose Annotate Screenshot from the browser menu or device viewer. Drag to select a region or keep the entire frame. Review the image for private information and optionally add a comment. Invalid selections block attachment. The image goes into your draft, where you can remove it before sending.

## Devices

Choose a target in Devices. Check the privacy prompt before viewing a physical device. These previews use low-rate screenshots. Hidden tabs stop requesting frames.

| Target | Local controls | Agent capabilities |
| --- | --- | --- |
| iOS Simulator | Boot, preview, screenshot, appearance, links, install and launch apps, import media, text size and simulated location. Veil-owned simulators support test pushes and app permissions. | Capture, inspect capabilities and launch apps after a grant |
| Android Emulator | Headless boot, preview, gestures, navigation keys, limited text, appearance, text size, rotation, Wi-Fi and cellular settings, links, install and launch apps, reverse thread ports | Capture, read UI hierarchy, input and launch apps after a grant |
| iPhone or iPad | Readiness guidance and best-effort snapshots when the system channel is available | None |
| Physical Android device | Debug authorization status, preview, gestures, navigation, limited text, links and app launch | None |

In Simulator Tools, target one app for a permission change or test push. Use a JSON payload of at most 4096 bytes with an `aps` dictionary. Specify the recipient in the bundle ID field. Permission changes may cause the simulator to quit the affected app.

Only simulators started by Veil with a verifiable boot identity are eligible for shutdown or agent control. The host attempts cleanup after 15 minutes of inactivity. It checks the Android process identity or iOS boot marker first. It leaves pairing, unlocking and enabling developer mode to you.

Grant access from the viewer to the current thread and agent instance for up to 15 minutes. Closing a preview leaves the grant active. Take over before entering personal information. Host and project denials take precedence. The tools are `veil_device_list`, `veil_device_open`, `veil_device_screenshot`, `veil_device_snapshot` and `veil_device_input`. Only granted simulators appear. Input needs a fresh frame ID. Taking over discards pending image and hierarchy results and blocks subsequent agent requests.

## Assign and review a task

1. Write a draft in chat and choose the task action. If the chat has no project and projects are available, select one. A scratch directory starts without your project files. Cancelling the picker keeps the draft.
2. To add acceptance criteria or save a to-do, convert a sent message into a task from its menu. The status below the message links back to the task.
3. Handle tool approvals on Home. Check the workspace and delivery diff before accepting. Request changes with a comment or continue in the task thread. Merge separately after acceptance.

Use `veil task show <task-id>` to see acceptance criteria and the delivery ID. Specify `--agent` with `--model`. Choose either a member or an agent. If the project defines a verification command, run `veil task verify <task-id>` and check the command before trusting it.

## Diagnostics and updates

Start protocol tracing in Host settings and reproduce the issue. Tracing defaults to off and stops after 15 minutes. Up to 256 samples per connection are retained for the eight most recent connections in memory. Stop and clear, start another capture or restart the host to erase them. Pooled connections can span multiple turns.

Export one connection or all captured connections. The local report includes versions, connection status, selected settings, checks and optional relative timing, direction, frame size and a fixed set of message categories. It omits message bodies, paths, native IDs and account names. This action neither enables the developer `--trace` option nor reads existing trace files.

Release builds can pass `VEIL_RELEASE_REPOSITORY=OWNER/REPOSITORY` to `xcodebuild`. Builds with no configured repository make no update requests. Choose Check for Updates in What's New to query the [latest public GitHub release](https://docs.github.com/en/rest/releases/releases#get-the-latest-release). Stable tags must look like `1.2.3` or `v1.2.3`. The app can open that repository's release page. Installation and host restart remain manual.

## Validation and remaining work

- Run `make check`, `make build`, `make test` and `make app`. The last command regenerates the project and builds the Mac application.
- Run `python3 Scripts/test-mobile.py both` for disposable simulator tests. The default targets require an iPhone 16 device type with iOS 26.5 and an Android 33 Google APIs arm64 image. Use `ios` or `android` to run one platform, and `--android-image` to choose another installed SDK image.
- The M2 tests cover replay, local VP, worktree review, gates, verification and integration. Paid cross-provider sessions, remote PR publication and physical devices require separate validation.
- ⌘K opens the command palette. ⌥Space opens supervised quick entry. Customize shortcuts in Settings. Host settings also include a local export of approvals and browser control changes recorded since this feature was introduced.

| Milestone | Remaining validation and development |
| --- | --- |
| M2 | Long multi-model sessions with official CLIs, quota failures, remote publishing and interactive gates |
| M3 | Streaming, iOS touch and multi-touch, logs, app termination, additional settings, physical-device readiness, high-risk approvals, device tools and multi-window performance |
| M4 | Sanitized system logs, trace rotation, production release source, signing and update handover, OS and hardware matrix, accessibility, brand and license review |
| P2 | ONB-18, THR-12/16, MA-26/45/46, SRF-10, BRW-09, MAC-09 and I18N-10 |
