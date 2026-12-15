#!/usr/bin/env bash
# Enforces the module rules in AGENTS.md and architecture §4.2, §6.6, §19.1.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import json
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(".").resolve()
errors = []


def swift_files(rel_roots, exclude_files=(), exclude_generated=True):
    files = []
    for rel in rel_roots:
        base = ROOT / rel
        if not base.exists():
            continue
        if base.is_file():
            files.append(base)
            continue
        for p in sorted(base.rglob("*.swift")):
            parts = p.relative_to(ROOT).parts
            if ".build" in parts:
                continue
            if exclude_generated and "Generated" in parts:
                continue
            if str(p.relative_to(ROOT)) in exclude_files:
                continue
            files.append(p)
    return files


# 1. Client code must depend on VeilKit only.
host_import_rx = re.compile(
    r"^\s*(?:@testable\s+)?import\s+(VeilEngine|VeilProviders|VeilWorkspace|VeilToolchain|VeilSystem|VeilHostServices|GRDB)\b",
    re.MULTILINE,
)
for p in swift_files(["Apps/VeilMac", "Apps/VeilCLI", "Packages/VeilKit"], exclude_generated=False):
    text = p.read_text(encoding="utf-8", errors="replace")
    for m in host_import_rx.finditer(text):
        line = text[: m.start()].count("\n") + 1
        errors.append(f"{p.relative_to(ROOT)}:{line}: client code must depend on VeilKit only ({m.group(0).strip()})")

# The declared dependency graph (root Package.swift and project.yml) must agree:
# no client target may reach a host module, directly or transitively.
HOST_TARGETS = {"CVeilFile", "CVeilPTY", "VeilSystem", "VeilEngine", "VeilProviders", "VeilWorkspace", "VeilToolchain",
                "VeilSurfaces", "VeilHostServices", "VeilAccountUsage", "veild"}
CLIENT_TARGETS = {"VeilProtocol", "VeilTransport", "VeilClientRuntime", "VeilMedia", "VeilUI", "veil",
                  "VeilProtocolTests", "VeilTransportTests", "VeilClientRuntimeTests", "VeilUITests", "VeilCLITests"}
dump = subprocess.run(["swift", "package", "dump-package"], cwd=ROOT, capture_output=True, text=True)
if dump.returncode != 0:
    errors.append(f"Package.swift: swift package dump-package failed: {dump.stderr.strip()[:300]}")
else:
    graph = {}
    for target in json.loads(dump.stdout)["targets"]:
        names = []
        for dependency in target.get("dependencies", []):
            for kind in ("byName", "target", "product"):
                if kind in dependency and dependency[kind]:
                    names.append(dependency[kind][0])
        graph[target["name"]] = names
    unknown = (HOST_TARGETS | CLIENT_TARGETS) - set(graph) - {"VeilAccountUsage"}
    for name in sorted(unknown):
        errors.append(f"Package.swift: architecture check lists unknown target {name}")
    for name in sorted(set(graph) - HOST_TARGETS - CLIENT_TARGETS):
        if not name.endswith("Tests") and name != "VeilTestSupport":
            errors.append(f"Package.swift: classify new target {name} as client or host in check-architecture.sh")

    def reach(start):
        seen, stack = set(), list(graph.get(start, []))
        while stack:
            node = stack.pop()
            if node in seen:
                continue
            seen.add(node)
            stack.extend(graph.get(node, []))
        return seen

    for client in sorted(CLIENT_TARGETS & set(graph)):
        for host in sorted(reach(client) & HOST_TARGETS):
            errors.append(f"Package.swift: client target {client} must not depend on host module {host}")

app_products, in_app = set(), False
for line in (ROOT / "project.yml").read_text(encoding="utf-8").splitlines():
    if re.match(r"^  [A-Za-z]", line):
        in_app = line.strip() == "VeilMac:"
    elif in_app:
        match = re.match(r"^\s+product:\s*(\S+)", line)
        if match:
            app_products.add(match.group(1))
for product in sorted(app_products - CLIENT_TARGETS):
    errors.append(f"project.yml: the Mac app must depend on VeilKit products only ({product})")

# 2. Host code must not use UI frameworks or carry localized resources.
ui_import_rx = re.compile(r"^\s*import\s+(SwiftUI|AppKit|UIKit)\b", re.MULTILINE)
for p in swift_files(["Packages/VeilHostKit", "Apps/VeilHost"], exclude_generated=False):
    text = p.read_text(encoding="utf-8", errors="replace")
    for m in ui_import_rx.finditer(text):
        line = text[: m.start()].count("\n") + 1
        errors.append(f"{p.relative_to(ROOT)}:{line}: host code must not use UI frameworks ({m.group(0).strip()})")

for rel in ["Packages/VeilHostKit", "Apps/VeilHost"]:
    base = ROOT / rel
    if not base.exists():
        continue
    for p in sorted(base.rglob("*")):
        parts = p.relative_to(ROOT).parts
        if ".build" in parts:
            continue
        if p.suffix in (".xcstrings", ".strings", ".stringsdict"):
            errors.append(f"{p.relative_to(ROOT)}: host code must not carry localized resources")

# 3. Never kill processes by name.
kill_rx = re.compile(r'\b(?:pkill|killall)\b|"(?:pkill|killall)"')
for p in swift_files(["Packages", "Apps"], exclude_generated=False):
    text = p.read_text(encoding="utf-8", errors="replace")
    for i, line in enumerate(text.splitlines(), 1):
        if kill_rx.search(line):
            errors.append(f"{p.relative_to(ROOT)}:{i}: never kill processes by name; only recorded process stamps (§6.6)")

# 4. Hardcoded driver-name branching is forbidden outside VeilProviders and VeilToolchain/Manifest.swift.
DRIVERS = r"(?:codex|claude|antigravity|kiro|grok|kimi|zcode|pi|opencode|devin|replay)"
IDENT = r"(?:driver|kind)"
driver_patterns = [
    re.compile(rf'\b{IDENT}\s*(?:==|!=)\s*"{DRIVERS}"'),
    re.compile(rf'"{DRIVERS}"\s*(?:==|!=)\s*\b{IDENT}\b'),
    re.compile(rf'case\s+[^:\n]*"{DRIVERS}"'),
    re.compile(rf'\b{IDENT}\.(?:lowercased|uppercased)\(\)\s*(?:==|!=)\s*"{DRIVERS}"'),
    re.compile(rf'\b{IDENT}\.caseInsensitiveCompare\(\s*"{DRIVERS}"\s*\)'),
    re.compile(rf'\b{IDENT}\.hasPrefix\(\s*"{DRIVERS}"\s*\)'),
    re.compile(rf'\["[^"]*{DRIVERS}[^"]*"\]\.contains'),
]
branch_roots = [
    "Packages/VeilHostKit/Sources/VeilEngine",
    "Packages/VeilHostKit/Sources/VeilHostServices",
    "Packages/VeilHostKit/Sources/VeilWorkspace",
    "Packages/VeilHostKit/Sources/VeilSystem",
    "Packages/VeilHostKit/Sources/VeilToolchain",
    "Packages/VeilKit/Sources",
    "Apps/VeilMac/Sources",
    "Apps/VeilCLI/Sources",
]
allowed_driver_files = {
    "Packages/VeilHostKit/Sources/VeilEngine/Store.swift",
    "Packages/VeilHostKit/Sources/VeilToolchain/Manifest.swift",
}
for p in swift_files(branch_roots, exclude_files=allowed_driver_files, exclude_generated=True):
    lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
    for i, line in enumerate(lines, 1):
        for pat in driver_patterns:
            if pat.search(line):
                errors.append(f"{p.relative_to(ROOT)}:{i}: hardcoded driver-name branching is forbidden outside VeilProviders and VeilToolchain/Manifest.swift")
                break

# 6. Agent credentials are read only by the account-usage readers (PRV-09, C2).
#    Every other mention needs a reason here, so a new credential path is a reviewed change.
CREDENTIAL_RX = re.compile(r'"(?:access_token|refresh_token|id_token)"|credentials\.json|auth\.json|oauth-token|zcode-store\.key|data\.sqlite3|SQLITE_OPEN_READONLY|AES\.GCM')
CREDENTIAL_HOME = "Packages/VeilHostKit/Sources/VeilProviders/AccountUsage/"
CREDENTIAL_ALLOW = {
    "Packages/VeilHostKit/Sources/VeilProviders/ProtocolTrace.swift": "redacts these keys from protocol traces",
    "Packages/VeilHostKit/Sources/VeilProviders/ZCodeStandalone.swift": "creates the isolated instance's own store key during setup (PRV-14)",
    "Packages/VeilHostKit/Sources/VeilProviders/ACP.swift": "points GROK_AUTH_PATH into the instance's isolated home",
    "Packages/VeilHostKit/Sources/VeilHostServices/SkillPackages.swift": "refuses to import credential files with a skill",
}
# 7. Network clients: only these files open outbound connections, each for a stated reason.
NETWORK_RX = re.compile(r"\b(?:URLSession|URLRequest|NWConnection)\b")
NETWORK_ALLOW = {
    CREDENTIAL_HOME: "official account-usage endpoints, with the instance's own credentials (PRV-09)",
    "Packages/VeilHostKit/Sources/VeilProviders/OpenCodeHTTP.swift": "the loopback `opencode serve` the host started",
    "Packages/VeilHostKit/Sources/VeilProviders/Replay.swift": "the replay agent calls the host's own MCP server",
    "Packages/VeilHostKit/Sources/VeilSurfaces/Actions+Extended.swift": "browser downloads a page action asked for",
    "Packages/VeilHostKit/Sources/VeilSystem/LoopbackHTTP.swift": "the host's loopback HTTP server",
    "Packages/VeilHostKit/Sources/VeilHostServices/Host+Manifest.swift": "fetches the signed agent manifest",
    "Packages/VeilHostKit/Sources/VeilHostServices/AgentReleases.swift": "latest version numbers from each agent's official release feed (ONB-05)",
    "Packages/VeilHostKit/Sources/VeilHostServices/HostDoctor.swift": "reachability of the manifest's install domains",
    "Packages/VeilHostKit/Sources/VeilHostServices/MCPCompatFigma.swift": "the user's Figma MCP integration",
    "Packages/VeilHostKit/Sources/VeilHostServices/MCPConnectionTest.swift": "tests an MCP server the user configured",
    "Packages/VeilHostKit/Sources/VeilHostServices/MCPStdioBridge.swift": "bridges stdio MCP clients to the host's loopback server",
    "Packages/VeilHostKit/Sources/VeilHostServices/MCPStreamableHTTPProxy.swift": "proxies an MCP server the user configured",
    "Packages/VeilKit/Sources/VeilClientRuntime/ReleaseCheck.swift": "checks for a newer Veil release",
    "Packages/VeilKit/Sources/VeilUI/MarkdownRemoteImage.swift": "images in rendered Markdown",
}
for rule, rx, allowed, home in [("credential handling", CREDENTIAL_RX, CREDENTIAL_ALLOW, CREDENTIAL_HOME),
                                ("network client", NETWORK_RX, NETWORK_ALLOW, CREDENTIAL_HOME)]:
    for p in swift_files(["Packages", "Apps"], exclude_generated=True):
        rel = str(p.relative_to(ROOT))
        if "/Tests/" in rel or rel.startswith(home) or rel in allowed:
            continue
        for i, line in enumerate(p.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
            if rx.search(line):
                errors.append(f"{rel}:{i}: {rule} outside its allowlist; move it to {home} or add a reason in check-architecture.sh")
                break
    for rel in allowed:
        if not (ROOT / rel).exists():
            errors.append(f"check-architecture.sh: allowlisted path {rel} no longer exists")

# 5. Non-generated Swift source files must not exceed 1000 lines.
for p in swift_files(["Packages/VeilKit/Sources", "Packages/VeilHostKit/Sources", "Apps/VeilMac/Sources", "Apps/VeilHost/Sources", "Apps/VeilCLI/Sources"], exclude_generated=True):
    line_count = len(p.read_text(encoding="utf-8", errors="replace").splitlines())
    if line_count > 1000:
        errors.append(f"{p.relative_to(ROOT)}: {line_count} lines (limit 1000)")

if errors:
    for e in errors:
        print(f"check-architecture: {e}", file=sys.stderr)
    sys.exit(1)
print("check-architecture: ok")
PY
