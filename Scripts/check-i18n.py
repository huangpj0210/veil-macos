#!/usr/bin/env python3
"""Fails when user-visible text bypasses the String Catalogs (I18N-01, §19.5).

- Every catalog key is translated in every shipped language, with matching
  placeholders (including plural variations).
- Every literal key used by UI code exists in that code's catalog.
- UI code shows no hardcoded literal text (`Text(verbatim: "…")`, `print("…")`).
- Every error code the host can emit has client text.
"""
import json, pathlib, re, sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
LANGUAGES = ["en", "zh-Hans", "zh-Hant", "ja", "ko"]
# catalog -> source folders whose literal keys resolve against it
CATALOGS = {
    "Apps/VeilCLI/Sources/veil/Localizable.xcstrings": ["Apps/VeilCLI/Sources"],
    "Packages/VeilKit/Sources/VeilUI/Localizable.xcstrings": ["Packages/VeilKit/Sources/VeilUI"],
    "Apps/VeilMac/Resources/Localizable.xcstrings": ["Apps/VeilMac/Sources"],
}
# Catalogs that render host error codes as `error.<code>`.
ERROR_CATALOGS = ["Apps/VeilCLI/Sources/veil/Localizable.xcstrings", "Packages/VeilKit/Sources/VeilUI/Localizable.xcstrings"]

PLACEHOLDER = re.compile(r"%(?:\d+\$)?(?:@|lld|ld|d|u|f)")
KEY_CALL = re.compile(
    r'(?<![\w.])(?:Text|Button|Label|Section|LabeledContent|Toggle|Picker|ProgressView|Menu|Link|ContentUnavailableView|L|string)'
    r'\(\s*"((?:[^"\\]|\\.)*)"'
    r'|(?:String\(localized:|LocalizedStringKey\(|\.help\()\s*"((?:[^"\\]|\\.)*)"'
)
TERNARY_TEXT = re.compile(
    r'(?<![\w.])Text\(\s*[^()\n?]+\?\s*"((?:[^"\\]|\\.)*)"\s*:\s*"((?:[^"\\]|\\.)*)"'
)
HARDCODED = re.compile(r'(?:Text\(verbatim:|print\(|write\()\s*"((?:[^"\\]|\\.)*)"')
FALLBACK_LITERAL = re.compile(r'\?\?\s*"((?:[^"\\]|\\.)*)"')
LETTERS = re.compile(r"[A-Za-z\u4e00-\u9fff]")
# Supplemental scan for key-shaped literals passed through key-typed helper APIs
# (`mcpBadge`, `LocalizedStringKey` enum properties, transport labels, …), where
# the constructor-oriented KEY_CALL scan cannot see the localization use.
KEY_SCAN_IGNORE_CONTEXT = re.compile(
    r"accessibilityIdentifier|@AppStorage|static let \w+Key\b|ChromeButton\(|VeilLabels\.dynamic"
)
KEY_SCAN_DYNAMIC_TEMPLATES = {
    # Settings navigation keys are intentionally composed from the enum rawValue;
    # every concrete case has its own catalog entry.
    "settings.nav.%@",
    "settings.nav.%@.desc",
    "settings.nav.%@.keywords",
}
errors = []


def strip_interpolations(literal):
    """Replaces each balanced `\\( … )` with a placeholder token."""
    out, i = [], 0
    while i < len(literal):
        if literal.startswith("\\(", i):
            depth, j = 1, i + 2
            while j < len(literal) and depth:
                depth += {"(": 1, ")": -1}.get(literal[j], 0)
                j += 1
            out.append("%@")
            i = j
        else:
            out.append(literal[i])
            i += 1
    return "".join(out)


def arguments(text):
    """{position: type} for a format string; positional reuse (%1$@ twice) is fine."""
    found, implicit = {}, 0
    for match in re.finditer(r"%(?:(\d+)\$)?(@|lld|ld|d|u|f)", text):
        if match.group(1):
            position = int(match.group(1))
        else:
            implicit += 1
            position = implicit
        found[position] = match.group(2)
    return found


def normalize(key):
    return PLACEHOLDER.sub("%@", key)


def validate_variations(catalog, key, language, variations, expected):
    if not isinstance(variations, dict) or not variations:
        errors.append(f"{catalog}: '{key}' has empty variations in {language}")
        return
    found_unit = False
    for _, category in variations.items():
        if not isinstance(category, dict):
            continue
        for form, form_entry in category.items():
            if not isinstance(form_entry, dict):
                continue
            unit = form_entry.get("stringUnit")
            if not unit:
                errors.append(f"{catalog}: '{key}' ({language} {form}) missing stringUnit")
                continue
            found_unit = True
            if unit.get("state") != "translated":
                errors.append(f"{catalog}: '{key}' ({form}) is not translated in {language}")
            actual = arguments(unit.get("value", ""))
            if form in ("zero", "one"):
                if actual and actual != expected:
                    errors.append(f"{catalog}: '{key}' ({form}) placeholders differ in {language}")
            elif actual != expected:
                errors.append(f"{catalog}: '{key}' ({form}) placeholders differ in {language}")
    if not found_unit:
        errors.append(f"{catalog}: '{key}' has no leaf stringUnits in {language} variations")


catalog_keys = {}
for catalog, _ in CATALOGS.items():
    data = json.loads((ROOT / catalog).read_text())
    keys = set()
    for key, entry in data["strings"].items():
        keys.add(normalize(key))
        localizations = entry.get("localizations", {})
        expected = arguments(key)
        for language in LANGUAGES:
            unit = localizations.get(language, {}).get("stringUnit")
            variations = localizations.get(language, {}).get("variations")
            if not unit and not variations:
                errors.append(f"{catalog}: '{key}' has no {language} translation")
                continue
            if unit:
                if unit.get("state") != "translated":
                    errors.append(f"{catalog}: '{key}' is not translated in {language}")
                if arguments(unit.get("value", "")) != expected:
                    errors.append(f"{catalog}: '{key}' placeholders differ in {language}")
            if variations:
                validate_variations(catalog, key, language, variations, expected)
    catalog_keys[catalog] = keys

for catalog, folders in CATALOGS.items():
    key_literal_scan = None
    if catalog == "Apps/VeilMac/Resources/Localizable.xcstrings":
        prefixes = sorted({key.split(".", 1)[0] for key in catalog_keys[catalog] if "." in key}, key=len, reverse=True)
        if prefixes:
            key_literal_scan = re.compile(
                r'"((?:' + "|".join(map(re.escape, prefixes)) + r')\.[A-Za-z0-9_.]+(?:[^"\\]|\\.)*)"'
            )
    for folder in folders:
        for path in sorted((ROOT / folder).rglob("*.swift")):
            source = path.read_text()
            checked_keys = set()
            for match in KEY_CALL.finditer(source):
                literal = match.group(1) if match.group(1) is not None else match.group(2)
                if not literal or not LETTERS.search(strip_interpolations(literal).replace("%@", "")):
                    continue
                key = normalize(strip_interpolations(literal))
                line = source[: match.start()].count("\n") + 1
                checked_keys.add((line, key))
                if key not in catalog_keys[catalog]:
                    errors.append(f"{path.relative_to(ROOT)}:{line}: '{key}' is not in {catalog}")
            for match in TERNARY_TEXT.finditer(source):
                for idx in (1, 2):
                    literal = match.group(idx)
                    if not literal or not LETTERS.search(strip_interpolations(literal).replace("%@", "")):
                        continue
                    key = normalize(strip_interpolations(literal))
                    line = source[: match.start()].count("\n") + 1
                    checked_keys.add((line, key))
                    if key not in catalog_keys[catalog]:
                        errors.append(f"{path.relative_to(ROOT)}:{line}: '{key}' is not in {catalog}")
            if key_literal_scan:
                source_lines = source.splitlines()
                for match in key_literal_scan.finditer(source):
                    literal = match.group(1)
                    if "/" in literal:
                        continue
                    stripped = strip_interpolations(literal)
                    if not LETTERS.search(stripped.replace("%@", "")):
                        continue
                    key = normalize(stripped)
                    line = source[: match.start()].count("\n") + 1
                    if (line, key) in checked_keys:
                        continue
                    source_line = source_lines[line - 1]
                    # Error codes compared with the wire value are not localization keys.
                    column = match.start() - source.rfind("\n", 0, match.start()) - 1
                    if re.search(r"\.code\s*(?:==|!=)\s*$", source_line[:column]):
                        continue
                    # Only the icon is an SF Symbol. Check the help key on the same line.
                    if re.search(r"\bRoundToolbarButton\(\s*icon:\s*$", source_line[:column]):
                        continue
                    if KEY_SCAN_IGNORE_CONTEXT.search(source_line) or key in KEY_SCAN_DYNAMIC_TEMPLATES:
                        continue
                    if key not in catalog_keys[catalog]:
                        errors.append(f"{path.relative_to(ROOT)}:{line}: '{key}' is not in {catalog}")
            for match in HARDCODED.finditer(source):
                text = strip_interpolations(match.group(1)).replace("%@", "")
                text = re.sub(r"\\[nt]", "", text)
                if LETTERS.search(text):
                    line = source[: match.start()].count("\n") + 1
                    errors.append(f"{path.relative_to(ROOT)}:{line}: hardcoded user-visible text \"{match.group(1)}\"")
            if catalog != "Apps/VeilCLI/Sources/veil/Localizable.xcstrings":
                for line_no, line in enumerate(source.splitlines(), 1):
                    if ("Text(" in line or "Label(" in line or "Button(" in line) and "Text(verbatim:" not in line:
                        for fm in FALLBACK_LITERAL.finditer(line):
                            lit = strip_interpolations(fm.group(1)).replace("%@", "")
                            if LETTERS.search(lit) and normalize(fm.group(1)) not in catalog_keys[catalog]:
                                errors.append(f"{path.relative_to(ROOT)}:{line_no}: unlocalized UI fallback \"{fm.group(1)}\"")

codes = set()
for path in (ROOT / "Packages").rglob("*.swift"):
    if "/Tests/" in str(path) or "/.build/" in str(path):
        continue
    source = path.read_text()
    if path.name == "ErrorCodes.swift":
        codes.update(re.findall(r'static let \w+ = "([a-z_]+\.[a-z_.]+)"', source))
    codes.update(re.findall(r'DomainError\("([a-z_]+\.[a-z_.]+)"', source))
    codes.update(re.findall(r'problem:\s*"([a-z_]+\.[a-z_.]+)"', source))
    codes.update(re.findall(r'VP(?:Veil|Remote)Error\(code:\s*"([a-z_]+\.[a-z_.]+)"', source))
for catalog in ERROR_CATALOGS:
    for code in sorted(codes):
        if f"error.{code}" not in catalog_keys[catalog]:
            errors.append(f"{catalog}: no text for error code '{code}'")

BUILTIN_TOOL_SOURCES = [
    ROOT / "Packages/VeilHostKit/Sources/VeilSurfaces/Catalog.swift",
    ROOT / "Packages/VeilHostKit/Sources/VeilHostServices/HostTools.swift",
]
builtin_tools = set()
for src in BUILTIN_TOOL_SOURCES:
    builtin_tools.update(re.findall(r'Tool\(\s*name:\s*"(veil_[a-z0-9_]+)"', src.read_text()))

mcp_labels = pathlib.Path("Apps/VeilMac/Sources/MCPPresentation.swift")
label_entries = re.findall(
    r'"(veil_[a-z0-9_]+)"\s*:\s*\.init\(\s*"(mcp\.builtin\.tool\.[a-z0-9_]+)\.title"\s*,\s*"\2"\s*\)',
    (ROOT / mcp_labels).read_text(),
)
# The literal-key scan above checks both strings in the Mac catalog. Also check
# coverage against the actual host catalogs and guard against duplicate IDs.
mapped_tools = {name for name, _ in label_entries}
if len(mapped_tools) != len(label_entries):
    errors.append(f"{mcp_labels}: duplicate built-in MCP tool ID")
if not builtin_tools:
    errors.append("check-i18n: found 0 built-in MCP tools in Catalog.swift / HostTools.swift")
else:
    for tool in sorted(builtin_tools - mapped_tools):
        errors.append(f"{mcp_labels}: missing localized title or description for built-in MCP tool '{tool}'")

if errors:
    print("\n".join(errors), file=sys.stderr)
    print(f"check-i18n: {len(errors)} problem(s)", file=sys.stderr)
    sys.exit(1)
print(f"check-i18n: ok ({sum(len(k) for k in catalog_keys.values())} keys, {len(codes)} error codes, {len(builtin_tools)} builtin tools)")
