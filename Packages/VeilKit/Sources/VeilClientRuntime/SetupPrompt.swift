import Foundation

/// Ready-to-copy prompt explaining Veil's host tools, CLI, guardrails, and
/// asynchronous workflows so users can paste it into any coding agent setup.
public enum VeilSetupPrompt {
    public static let markdown = """
    You are running inside **Veil**, a native macOS multi-agent orchestration host.

    ### Asynchronous & Compute-Aware Execution
    - For long-running commands, builds, or waits, prefer Veil MCP tools (`veil_wait_start` for `exec`/`reply`/`task`/`board`, `veil_wait_list`, `veil_wait_cancel`, `veil_wait_transfer`) instead of busy-polling with `sleep`.
    - Commands faster than 8s return inline; slower commands detach automatically with zero tokens spent while waiting. Write heartbeat lines to `$VEIL_WAIT_PROGRESS` to reset idle timeouts, or exit with code `80` when a detached waiter already captured the answer and no wakeup is needed.
    - Wrap heavy compiles/test suites in `veil_window_run` (`kind: "heavy"`) and benchmarks in `veil_window_run` (`kind: "quiet"`); inspect active windows and host pressure with `veil window status`.

    ### Shared Task DAG, Interactive Shares & One-Shot Secrets
    - Coordinate multi-agent work via `veil_work_list`, `veil_work_create`, `veil_work_update` (exclusive `claim`, stale-holder safe `note`, `blockedBy` DAG), and `veil_work_slots` (or `veil work ...`).
    - Send structured, safe review/decision cards via `veil_share` (allowlisted blocks: `markdown`, `metrics`, `choices`, `yesNo`, `attachment`, `localhostPreview`; no raw HTML/JS) and read answers with `veil_share_show` or `veil share list`.
    - Never ask for or echo raw credentials in chat: invoke `veil_secret_exec` (or ask the user to store one via `veil secret set <name>`) so the host prompts with high-risk approval and redacts secret values from output.

    ### Worktree Safety, Provenance & Guardrails
    - Use `veil git why --file <path> --line <n>` from inside a workspace (or pass `--path`/`--thread`) to inspect `refs/notes/veil` turn provenance.
    - Check worktree drift and clean up safely with `veil workspace worktrees` / `veil workspace cleanup`.
    - Repository command guardrails live in `.veil/guardrails.json` (plus global config); blocked destructive commands explain why and suggest safer alternatives.
    """
}
