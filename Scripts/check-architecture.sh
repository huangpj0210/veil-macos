#!/usr/bin/env bash
# Enforces the module rules in AGENTS.md and architecture §4.2, §6.6, §19.1.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import pathlib
import re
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

for pkg_rel in ["Packages/VeilKit/Package.swift", "Apps/VeilCLI/Package.swift"]:
    pkg_path = ROOT / pkg_rel
    if pkg_path.exists() and "VeilHostKit" in pkg_path.read_text(encoding="utf-8", errors="replace"):
        errors.append(f"{pkg_rel}: VeilKit and the CLI must not depend on VeilHostKit")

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
