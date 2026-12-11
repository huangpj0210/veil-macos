#!/usr/bin/env python3
"""Regenerates the agent images in VeilUI's asset catalog.

- `agent.<driver>`: each vendor's mark from lobe-icons (MIT), pinned below,
  rendered by headless Chrome at 1x/2x/3x. CoreSVG cannot draw these SVGs
  as published (packed arc flags, blur filters), so the catalog gets PNGs.
  The marks belong to their vendors: requirements §7.3 C6 asks for written
  permission before any release that shows them.
- lobe-icons has no ZCode mark, so `agent.zcode` comes from the glyph in
  zai-org/ZCode (Apache-2.0), `packages/ui/src/assets/provider-icons/logo-zai.svg`
  at commit 82a618d43999, embedded below with its tile and outline removed.
- lobe-icons only carries a monochrome `pi.svg`, so `agent.pi` embeds Pi 1.0's
  official tri-color primary mark from `https://pi.dev/logo.svg` (recentered
  onto a 32-unit square grid).
- `robot`: Veil's own agent symbol, a custom SF Symbol (template v3, three
  interpolatable Small weights) drawn from filled outlines.

Usage: Scripts/gen-agent-icons.py [driver ...]  (needs npm and Google Chrome or CHROME env)
"""
import json, os, pathlib, re, shutil, subprocess, sys, tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
CATALOG = ROOT / "Packages/VeilKit/Sources/VeilUI/Assets.xcassets"
LOBE = "@lobehub/icons-static-svg@1.107.0"
CHROME = os.environ.get("CHROME", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
POINTS = 32
# driver -> (lobe-icons file or None for an embedded mark, fill for
# currentColor marks, template image, viewBox)
MARKS = {
    "claude": ("claude-color", None, False, None),
    # Without its white tile the Codex mark only fills the middle 18 units.
    "codex": ("codex-color", None, False, "3 3 18 18"),
    "antigravity": ("antigravity-color", None, False, None),
    "kiro": ("kiro", "#9046FF", False, None),
    "grok": ("grok", "#000000", True, None),
    "kimi": ("kimi-color", None, False, None),
    # A monochrome mark like Grok's: template, so tiles tint it primaryText.
    "zcode": (None, "#000000", True, None),
    "pi": (None, None, False, None),
    "opencode": (None, "#000000", True, None),
    "devin": ("devin-color", None, False, None),
}

# The ZCode glyph (three strokes of the Z) in the 18-unit space of the
# upstream logo, recentered on a square canvas so it spans about 85% of the
# width like the lobe-icons marks; the viewBox is final, no cropping needed.
ZCODE_SVG = """<svg xmlns="http://www.w3.org/2000/svg" width="1em" height="1em" viewBox="1.96074 1.97941 13.57855 13.57855">
<path d="M9.03854 3.86902L8.2306 5.01755C8.1036 5.19645 7.89598 5.306 7.67092 5.306H3.26767V3.86328C3.26767 3.86902 9.03854 3.86902 9.03854 3.86902Z" fill="currentColor"/>
<path d="M14.5209 3.86328L7.59573 13.6741H2.97913L9.90426 3.86328H14.5209Z" fill="currentColor"/>
<path d="M8.46146 13.6732L9.27514 12.5189C9.40214 12.34 9.60975 12.2305 9.83482 12.2305H14.2323V13.6732H8.46146Z" fill="currentColor"/>
</svg>"""

# Pi 1.0's official tri-color primary mark from https://pi.dev/logo.svg
# (4x4 square grid), normalized onto a 32-unit canvas with 2-unit margins
# (87.5% width, exact integer pixels at 32/64/96 px).
PI_SVG = """<svg xmlns="http://www.w3.org/2000/svg" width="1em" height="1em" viewBox="0 0 32 32">
<path fill="#F09082" d="M2 2H23V16H16V9H2Z"/>
<path fill="#4D9ABF" d="M2 9H9V16H16V23H9V30H2Z"/>
<path fill="#F1BE58" d="M23 16H30V30H23Z"/>
</svg>"""

# OpenCode geometric mark (32x40 centered inside a 44x44 square viewBox),
# rendered as a template image with a semi-transparent inner block.
OPENCODE_SVG = """<svg xmlns="http://www.w3.org/2000/svg" width="1em" height="1em" viewBox="-6 -2 44 44">
<path d="M24 32H8V16H24V32Z" fill="currentColor" fill-opacity="0.35"/>
<path d="M24 8H8V32H24V8ZM32 40H0V0H32V40Z" fill="currentColor"/>
</svg>"""

EMBEDDED_SVGS = {"zcode": ZCODE_SVG, "pi": PI_SVG, "opencode": OPENCODE_SVG}


def contents(**extra):
    return json.dumps({"info": {"author": "xcode", "version": 1}, **extra}, indent=2) + "\n"


def mark_svg(source, fill, size, view_box=None):
    svg = re.sub(r"<title>.*?</title>", "", source)
    if view_box:
        svg = svg.replace('viewBox="0 0 24 24"', f'viewBox="{view_box}"', 1)
    svg = svg.replace(' style="flex:none;line-height:1"', ' style="display:block"')
    svg = svg.replace('height="1em"', f'height="{size}"').replace('width="1em"', f'width="{size}"')
    # The color Codex mark sits on a white tile; cards draw their own.
    svg = re.sub(r'<path d="M19\.503 0H4\.496[^>]*></path>', "", svg)
    return svg.replace('fill="currentColor"', f'fill="{fill}"') if fill else svg


def render(svg, size, output, scratch):
    page = scratch / f"{output.stem}.html"
    page.write_text(f"<!doctype html><html><body style='margin:0;background:transparent;overflow:hidden'>{svg}</body></html>")
    headless = "--headless" if pathlib.Path(CHROME).name == "chrome-headless-shell" else "--headless=new"
    subprocess.run([CHROME, headless, "--disable-gpu", "--hide-scrollbars", "--no-first-run", "--no-default-browser-check",
                    f"--user-data-dir={scratch / 'profile'}", "--default-background-color=00000000", "--force-device-scale-factor=1",
                    f"--window-size={size},{size}", f"--screenshot={output}", page.as_uri()],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120)


def marks(scratch, selected=None):
    targets = list(MARKS.keys()) if not selected else selected
    subprocess.run(["npm", "pack", LOBE, "--silent"], cwd=scratch, check=True, stdout=subprocess.DEVNULL)
    archive = next(scratch.glob("*.tgz"))
    subprocess.run(["tar", "xzf", archive.name], cwd=scratch, check=True)
    icons = scratch / "package/icons"
    for driver in targets:
        name, fill, template, view_box = MARKS[driver]
        staged = scratch / f"agent.{driver}.imageset"
        shutil.rmtree(staged, ignore_errors=True)
        staged.mkdir(parents=True)
        images = []
        for scale in (1, 2, 3):
            file = f"agent.{driver}@{scale}x.png" if scale > 1 else f"agent.{driver}.png"
            source = EMBEDDED_SVGS[driver] if name is None else (icons / f"{name}.svg").read_text()
            render(mark_svg(source, fill, POINTS * scale, view_box), POINTS * scale, staged / file, scratch)
            images.append({"filename": file, "idiom": "universal", "scale": f"{scale}x"})
        properties = {"template-rendering-intent": "template"} if template else {}
        (staged / "Contents.json").write_text(contents(images=images, **({"properties": properties} if properties else {})))
        folder = CATALOG / f"agent.{driver}.imageset"
        shutil.rmtree(folder, ignore_errors=True)
        shutil.move(str(staged), str(folder))


# MARK: Robot symbol

K = 0.5522847498


def rounded(x, y, w, h, r, clockwise=True):
    """A rounded rectangle as cubic Béziers; holes run the other way (nonzero fill)."""
    r = min(r, w / 2, h / 2)
    k = K * r
    if clockwise:
        steps = [("M", x + r, y), ("L", x + w - r, y), ("C", x + w - r + k, y, x + w, y + r - k, x + w, y + r), ("L", x + w, y + h - r),
                 ("C", x + w, y + h - r + k, x + w - r + k, y + h, x + w - r, y + h), ("L", x + r, y + h),
                 ("C", x + r - k, y + h, x, y + h - r + k, x, y + h - r), ("L", x, y + r), ("C", x, y + r - k, x + r - k, y, x + r, y)]
    else:
        steps = [("M", x + r, y), ("C", x + r - k, y, x, y + r - k, x, y + r), ("L", x, y + h - r),
                 ("C", x, y + h - r + k, x + r - k, y + h, x + r, y + h), ("L", x + w - r, y + h),
                 ("C", x + w - r + k, y + h, x + w, y + h - r + k, x + w, y + h - r), ("L", x + w, y + r),
                 ("C", x + w, y + r - k, x + w - r + k, y, x + w - r, y), ("L", x + r, y)]
    return " ".join(step[0] + " ".join(f"{value:.3f}" for value in step[1:]) for step in steps) + " Z"


def robot(weight):
    """A robot head for one stroke weight: x from 0, baseline at y = 0, up is negative."""
    ear = 6.0 + weight * 0.35
    width, top, bottom = 74.0, -60.0, 2.0
    height = bottom - top
    center = ear + width / 2
    stem = 9.0
    ball = 4.2 + weight * 0.32
    eye = 4.6 + weight * 0.32
    eye_y = top + height * 0.44
    mouth = min(weight, 9.0)
    ear_h = 18.0
    parts = [
        rounded(ear, top, width, height, 17.0),
        rounded(ear + weight, top + weight, width - 2 * weight, height - 2 * weight, max(17.0 - weight, 2.0), clockwise=False),
        rounded(center - weight / 2, top - stem, weight, stem + weight / 2, 0.001),
        rounded(center - ball, top - stem - 2 * ball + weight / 4, 2 * ball, 2 * ball, ball),
        rounded(ear + width * 0.32 - eye, eye_y - eye, 2 * eye, 2 * eye, eye),
        rounded(ear + width * 0.68 - eye, eye_y - eye, 2 * eye, 2 * eye, eye),
        rounded(center - width * 0.15, top + height * 0.71 - mouth / 2, width * 0.30, mouth, mouth / 2),
        rounded(0, eye_y - ear_h / 2, ear + 0.6, ear_h, min(2.6, ear / 2)),
        rounded(ear + width - 0.6, eye_y - ear_h / 2, ear + 0.6, ear_h, min(2.6, ear / 2)),
    ]
    return " ".join(parts), ear * 2 + width


def symbol():
    weights = {"Ultralight-S": (2.0, 500), "Regular-S": (6.4, 1400), "Black-S": (12.0, 2300)}
    guide = 'style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;"'
    lines, groups = [], []
    for name, (weight, x) in weights.items():
        path, width = robot(weight)
        groups.append(f'  <g id="{name}" transform="matrix(1 0 0 1 {x} 696)">\n   <path d="{path}"/>\n  </g>')
        lines.append(f'  <line id="left-margin-{name}" {guide} x1="{x}" x2="{x}" y1="600.785" y2="720.121"/>')
        lines.append(f'  <line id="right-margin-{name}" {guide} x1="{x + width:.3f}" x2="{x + width:.3f}" y1="600.785" y2="720.121"/>')
    for scale, baseline in (("S", 696), ("M", 1126), ("L", 1556)):
        lines.append(f'  <line id="Baseline-{scale}" {guide} x1="263" x2="3036" y1="{baseline}" y2="{baseline}"/>')
        lines.append(f'  <line id="Capline-{scale}" {guide} x1="263" x2="3036" y1="{baseline - 70.459:.3f}" y2="{baseline - 70.459:.3f}"/>')
    newline = "\n"
    return f'''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">
<svg version="1.1" xmlns="http://www.w3.org/2000/svg" width="3300" height="2200">
 <g id="Notes">
  <rect height="2200" id="artboard" style="fill:white;opacity:1" width="3300" x="0" y="0"/>
  <text id="template-version" style="stroke:none;fill:black;font-family:sans-serif;font-size:13;" transform="matrix(1 0 0 1 3036 1933)">Template v.3.0</text>
  <text id="descriptive-name" style="stroke:none;fill:black;font-family:sans-serif;font-size:13;" transform="matrix(1 0 0 1 3036 1969)">robot</text>
 </g>
 <g id="Guides">
{newline.join(lines)}
 </g>
 <g id="Symbols">
{newline.join(groups)}
 </g>
</svg>
'''


def main():
    selected = sys.argv[1:]
    unknown = [d for d in selected if d not in MARKS]
    if unknown:
        raise SystemExit(f"Unknown driver(s): {', '.join(unknown)}. Expected: {', '.join(MARKS)}")
    CATALOG.mkdir(parents=True, exist_ok=True)
    if not selected:
        (CATALOG / "Contents.json").write_text(contents())
        folder = CATALOG / "robot.symbolset"
        folder.mkdir(exist_ok=True)
        (folder / "robot.svg").write_text(symbol())
        (folder / "Contents.json").write_text(contents(symbols=[{"filename": "robot.svg", "idiom": "universal"}]))
    with tempfile.TemporaryDirectory() as scratch:
        marks(pathlib.Path(scratch), selected=selected or None)
    print(f"Generated: {', '.join(sorted(path.name for path in CATALOG.iterdir() if path.is_dir()))}")


if __name__ == "__main__":
    main()
