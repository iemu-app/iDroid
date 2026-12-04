#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Generate and check iDroid Emu's application icon.

The icon is the Icon Composer document `Andarium/Andarium/Shared/iDroidEmu.icon`
(`ASSETCATALOG_COMPILER_APPICON_NAME`). This script is its generator: the
geometry below is the whole design, and the document's `icon.json` and layer
SVGs are written from it. Do not edit the document by hand, and do not open and
save it in Icon Composer, which rewrites the JSON; change this script instead.

    app-icon.py                 rewrite the document and the app's copy of the mark
    app-icon.py --verify        fail if either differs from the generator
    app-icon.py --render DIR    also export PNGs of every rendition into DIR
                                (needs Xcode's Icon Composer, `ictool`)

The design: an isometric cube drawn as a hexagon outline. The cube's front
vertical edge is the stem of an "i", whose dot is the mint circle on the top
face. On the left face the hexagon's left and lower-left edges, the top/left
face divider and a shorter middle arm form an "E"; on the right face a "D"
grows rightward from the same stem and shares the lower-right edge. Lines are
round-capped strokes, which Icon Composer and actool render as drawn.

Layers: the white strokes ("mark") and the mint dot ("dot") are separate
groups so the system lifts them as two pieces of glass. The background is a
solid navy, a deeper navy in the dark appearance; tinted renditions are left to
the system, which derives them from the layers' luminance.

The application draws the same mark in its own screens (`AppMark`), from
`Andarium/Andarium/Shared/AppMarkGeometry.swift`, which this script also writes:
the strokes, the dot and the colours in the icon's 1024-point canvas.
"""

import argparse
import json
import math
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DOCUMENT = ROOT / "Andarium" / "Shared" / "iDroidEmu.icon"
SWIFT = ROOT / "Andarium" / "Shared" / "AppMarkGeometry.swift"
ICTOOL = Path("/Applications/Xcode.app/Contents/Applications/Icon Composer.app"
              "/Contents/Executables/ictool")

CANVAS = 1024
CENTER = (512.0, 512.0)
RADIUS = 330.0          # hexagon circumradius
STROKE = 64             # line width of every stroke
MIDDLE_ARM = 0.6        # E's middle arm, as a fraction of the top and bottom arms
D_ARM = 0.26            # D's straight arms, fraction of the right face's width
D_CORNER_U = 0.34       # D's corner radius across the face
D_CORNER_V = 0.32       # D's corner radius down the face (< 0.5 leaves a straight side)
DOT_RADIUS = 64

WHITE = "#FFFFFF"
MINT = "#2FD69A"
NAVY = (0x1E, 0x1B, 0x4B)
NAVY_DARK = (0x10, 0x0E, 0x2A)

KAPPA = 0.5523          # cubic Bezier control distance for a quarter ellipse
RENDITIONS = ("Default", "Dark", "TintedLight", "TintedDark", "ClearLight", "ClearDark")


def point(p):
    return f"{p[0]:.1f} {p[1]:.1f}"


def geometry():
    cx, cy = CENTER
    xh, yh = RADIUS * math.sqrt(3) / 2, RADIUS / 2
    return {
        "top": (cx, cy - RADIUS), "upper_right": (cx + xh, cy - yh),
        "lower_right": (cx + xh, cy + yh), "bottom": (cx, cy + RADIUS),
        "lower_left": (cx - xh, cy + yh), "upper_left": (cx - xh, cy - yh),
        "center": (cx, cy),
        # Right face: u runs along the face toward the upper-right corner,
        # v runs down the front edge.
        "u": (xh, -yh), "v": (0.0, RADIUS),
    }


def on_right_face(g, u, v):
    c = g["center"]
    return (c[0] + u * g["u"][0] + v * g["v"][0], c[1] + u * g["u"][1] + v * g["v"][1])


def d_outline(g):
    """The D: stem on the front edge, arms of D_ARM, two rounded corners.

    Built in the right face's own coordinates and mapped onto it, so the
    letter lies on the face like the E on the other side.
    """
    a, ru, rv = D_ARM, D_CORNER_U, D_CORNER_V
    p = lambda u, v: on_right_face(g, u, v)
    return [("M", [p(0, 0)]), ("L", [p(a, 0)]),
            ("C", [p(a + KAPPA * ru, 0), p(a + ru, rv - KAPPA * rv), p(a + ru, rv)]),
            ("L", [p(a + ru, 1 - rv)]),
            ("C", [p(a + ru, 1 - rv + KAPPA * rv), p(a + KAPPA * ru, 1), p(a, 1)]),
            ("L", [p(0, 1)]), ("Z", [])]


def strokes():
    """The mark's three stroked paths, as (command, points) lists: the hexagon,
    the E's arms, and the D."""
    g = geometry()
    hexagon = [("M" if i == 0 else "L", [g[k]]) for i, k in enumerate(
        ("top", "upper_right", "lower_right", "bottom", "lower_left", "upper_left"))] + [("Z", [])]
    ul, ll, c = g["upper_left"], g["lower_left"], g["center"]
    middle = ((ul[0] + ll[0]) / 2, (ul[1] + ll[1]) / 2)
    middle_end = (middle[0] + MIDDLE_ARM * (c[0] - ul[0]), middle[1] + MIDDLE_ARM * (c[1] - ul[1]))
    e_arms = [("M", [ul]), ("L", [c]), ("M", [middle]), ("L", [middle_end])]
    return [hexagon, e_arms, d_outline(g)]


def svg_path(commands):
    return "".join(command + " ".join(point(p) for p in points) for command, points in commands)


def dot_center():
    g = geometry()
    t, c = g["top"], g["center"]
    return ((t[0] + c[0]) / 2, (t[1] + c[1]) / 2)   # middle of the top face


def svg(body):
    return (f'<svg xmlns="http://www.w3.org/2000/svg" width="{CANVAS}" height="{CANVAS}" '
            f'viewBox="0 0 {CANVAS} {CANVAS}">{body}</svg>\n')


def mark_svg():
    stroke = (f'fill="none" stroke="{WHITE}" stroke-width="{STROKE}" '
              'stroke-linecap="round" stroke-linejoin="round"')
    return svg("".join(f'<path d="{svg_path(path)}" {stroke}/>' for path in strokes()))


def dot_svg():
    x, y = dot_center()
    return svg(f'<circle cx="{x:.1f}" cy="{y:.1f}" r="{DOT_RADIUS}" fill="{MINT}"/>')


def swift_point(p):
    return f"CGPoint(x: {p[0]:.1f}, y: {p[1]:.1f})"


def swift_source():
    """AppMarkGeometry.swift: the mark, the dot and the colours for `AppMark`."""
    cases = {"M": "move", "L": "line", "C": "curve"}
    lines = []
    for path in strokes():
        for command, points in path:
            if command == "Z":
                lines.append("        .close,")
            else:
                lines.append(f"        .{cases[command]}({', '.join(swift_point(p) for p in points)}),")
    hexadecimal = lambda rgb: "0x" + "".join(f"{c:02X}" for c in rgb)
    return f"""// SPDX-License-Identifier: GPL-2.0-or-later
// Generated by Andarium/scripts/app-icon.py from the app icon's geometry; do not edit.

import CoreGraphics

/// The app icon's mark in the icon's own {CANVAS}-point canvas, for `AppMark`.
enum AppMarkGeometry {{
    enum Segment: Sendable {{
        case move(CGPoint)
        case line(CGPoint)
        case curve(CGPoint, CGPoint, CGPoint)
        case close
    }}

    static let canvas: CGFloat = {CANVAS}
    /// Every stroke's width; strokes have round caps and joins.
    static let stroke: CGFloat = {STROKE}
    /// The hexagon, the E's arms and the D, drawn white.
    static let strokes: [Segment] = [
{chr(10).join(lines)}
    ]
    /// The dot of the "i" on the top face.
    static let dotCenter = {swift_point(dot_center())}
    static let dotRadius: CGFloat = {DOT_RADIUS}
    /// sRGB: the background, the dark appearance's background, and the dot.
    static let navy: UInt32 = {hexadecimal(NAVY)}
    static let navyDark: UInt32 = {hexadecimal(NAVY_DARK)}
    static let mint: UInt32 = 0x{MINT[1:]}
}}
"""


def srgb(rgb):
    return "srgb:" + ",".join(f"{c / 255:.5f}" for c in (*rgb, 255))


def icon_json():
    def group(name):
        return {
            "name": name,
            "layers": [{"name": name, "image-name": f"{name}.svg"}],
            "shadow": {"kind": "neutral", "opacity": 0.5},
            "translucency": {"enabled": False, "value": 0.5},
        }
    document = {
        "fill-specializations": [
            {"value": {"solid": srgb(NAVY)}},
            {"appearance": "dark", "value": {"solid": srgb(NAVY_DARK)}},
        ],
        "groups": [group("dot"), group("mark")],   # first group is frontmost
        "supported-platforms": {"squares": "shared"},
    }
    return json.dumps(document, indent=2) + "\n"


def expected():
    return {
        "icon.json": icon_json(),
        "Assets/mark.svg": mark_svg(),
        "Assets/dot.svg": dot_svg(),
    }


def present(document):
    return {str(p.relative_to(document)) for p in document.rglob("*") if p.is_file()}


def verify(document, swift):
    files = expected()
    problems = []
    if not swift.is_file():
        problems.append(f"missing {swift.name}")
    elif swift.read_text() != swift_source():
        problems.append(f"differs: {swift.name}")
    for name, text in files.items():
        path = document / name
        if not path.is_file():
            problems.append(f"missing {name}")
        elif path.read_text() != text:
            problems.append(f"differs: {name}")
    for name in sorted(present(document) - set(files)):
        problems.append(f"not generated: {name}")
    return problems


def write(document, swift):
    swift.write_text(swift_source())
    if document.exists():
        shutil.rmtree(document)
    for name, text in expected().items():
        path = document / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)


def render(document, out):
    if not ICTOOL.is_file():
        sys.exit(f"app-icon.py: {ICTOOL} not found; --render needs Xcode's Icon Composer")
    out.mkdir(parents=True, exist_ok=True)
    for rendition in RENDITIONS:
        target = out / f"iDroidEmu-{rendition}.png"
        subprocess.run([str(ICTOOL), str(document), "--export-image", "--output-file", str(target),
                        "--platform", "iOS", "--rendition", rendition,
                        "--width", str(CANVAS), "--height", str(CANVAS), "--scale", "1"],
                       check=True, stdout=subprocess.DEVNULL)
        print(target)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--verify", action="store_true",
                        help="fail if the document differs from the generator")
    parser.add_argument("--render", type=Path, metavar="DIR",
                        help="export a PNG of every rendition into DIR")
    parser.add_argument("--document", type=Path, default=DOCUMENT, help=argparse.SUPPRESS)
    parser.add_argument("--swift", type=Path, default=SWIFT, help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.verify:
        problems = verify(args.document, args.swift)
        for problem in problems:
            print(f"app-icon.py: {args.document.name}: {problem}", file=sys.stderr)
        if problems:
            sys.exit("app-icon.py: run Andarium/scripts/app-icon.py to regenerate the icon")
    else:
        write(args.document, args.swift)
    if args.render:
        render(args.document, args.render)


if __name__ == "__main__":
    main()
