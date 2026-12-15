#!/usr/bin/env python3
"""Pseudolocalization & format-specifier integrity check (I18N-10)."""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CATALOGS = [
    ROOT / "Packages/VeilKit/Sources/VeilUI/Localizable.xcstrings",
    ROOT / "Apps/VeilCLI/Sources/veil/Localizable.xcstrings",
    ROOT / "Apps/VeilMac/Resources/Localizable.xcstrings",
]

PLACEHOLDER_RE = re.compile(r"%(?:\d+\$)?(?:lld|llu|ld|lu|d|u|f|@)")

ACCENTS = str.maketrans({
    "a": "à", "b": "ƀ", "c": "ç", "d": "ð", "e": "é", "f": "ƒ",
    "g": "ĝ", "h": "ĥ", "i": "î", "j": "ĵ", "k": "ķ", "l": "ļ",
    "m": "ɱ", "n": "ñ", "o": "ö", "p": "þ", "q": "ǫ", "r": "ŕ",
    "s": "š", "t": "ţ", "u": "ü", "v": "ṽ", "w": "ŵ", "x": "ẋ",
    "y": "ý", "z": "ž",
    "A": "À", "B": "Ɓ", "C": "Ç", "D": "Ð", "E": "É", "F": "Ƒ",
    "G": "Ĝ", "H": "Ĥ", "I": "Î", "J": "Ĵ", "K": "Ķ", "L": "Ļ",
    "M": "Ṁ", "N": "Ñ", "O": "Ö", "P": "Þ", "Q": "Ǫ", "R": "Ŕ",
    "S": "Š", "T": "Ţ", "U": "Ü", "V": "Ṽ", "W": "Ŵ", "X": "Ẋ",
    "Y": "Ý", "Z": "Ž",
})


def placeholders(text: str) -> list[str]:
    normalized = [re.sub(r"%\d+\$", "%", s) for s in PLACEHOLDER_RE.findall(text)]
    return sorted(normalized)


def pseudolocalize(text: str) -> str:
    """Expands plain text by ~35% with accented glyphs while keeping format specifiers verbatim."""
    parts = PLACEHOLDER_RE.split(text)
    specs = PLACEHOLDER_RE.findall(text)
    out: list[str] = []
    for idx, chunk in enumerate(parts):
        accented = chunk.translate(ACCENTS)
        pad_len = max(1, len(chunk) // 3)
        pad = "~" * min(pad_len, 8)
        out.append(accented + pad if accented.strip() else accented)
        if idx < len(specs):
            out.append(specs[idx])
    return f"[{''.join(out)}]"


def main() -> int:
    errors: list[str] = []
    checked = 0

    for catalog_path in CATALOGS:
        data = json.loads(catalog_path.read_text(encoding="utf-8"))
        for key, entry in data.get("strings", {}).items():
            locs = entry.get("localizations", {})
            en_val = (locs.get("en", {}).get("stringUnit", {}) or {}).get("value")
            zh_val = (locs.get("zh-Hans", {}).get("stringUnit", {}) or {}).get("value")
            zh_hant_val = (locs.get("zh-Hant", {}).get("stringUnit", {}) or {}).get("value")
            ja_val = (locs.get("ja", {}).get("stringUnit", {}) or {}).get("value")
            ko_val = (locs.get("ko", {}).get("stringUnit", {}) or {}).get("value")
            if not en_val or not zh_val or not zh_hant_val or not ja_val or not ko_val:
                continue
            checked += 1
            en_ph = placeholders(en_val)
            zh_ph = placeholders(zh_val)
            hant_ph = placeholders(zh_hant_val)
            ja_ph = placeholders(ja_val)
            ko_ph = placeholders(ko_val)
            if en_ph != zh_ph or en_ph != hant_ph or en_ph != ja_ph or en_ph != ko_ph:
                errors.append(
                    f"{catalog_path.relative_to(ROOT)}:{key}: format specifier mismatch "
                    f"en={en_ph} zh-Hans={zh_ph} zh-Hant={hant_ph} ja={ja_ph} ko={ko_ph}"
                )
            pseudo = pseudolocalize(en_val)
            if placeholders(pseudo) != en_ph:
                errors.append(
                    f"{catalog_path.relative_to(ROOT)}:{key}: pseudolocalization altered format specifiers"
                )

    if errors:
        for err in errors[:30]:
            print(f"check-pseudoloc: {err}", file=sys.stderr)
        return 1

    print(f"check-pseudoloc: ok ({checked} keys validated)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
