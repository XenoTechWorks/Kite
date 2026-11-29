#!/usr/bin/env python3
"""Renders the Papirus icons Vela uses into rootfs/usr/share/icons/papirus/<size>x<size>/<name>.png.

Vela reads PNGs only (lib/png.zig), and Papirus is SVG, so this rasterizes the same names the
Oxygen theme in rootfs has, at the same sizes. Needs Papirus installed (/usr/share/icons/Papirus,
or PAPIRUS=dir) and librsvg's Python binding (gi + Rsvg). Run on the host: python3 tools/papirus.py
"""
import os
import sys

import gi

gi.require_version("Rsvg", "2.0")
from gi.repository import Rsvg  # noqa: E402
import cairo  # noqa: E402

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
src = os.environ.get("PAPIRUS", "/usr/share/icons/Papirus")
oxygen = os.path.join(root, "rootfs/usr/share/icons/oxygen")
dest = os.path.join(root, "rootfs/usr/share/icons/papirus")
sizes = [16, 22, 32, 48, 64]
# Papirus calls a few things differently.
aliases = {
    "clock": ["org.gnome.clocks", "clock", "preferences-system-time"],
    "applications-toys": ["applications-toys", "xeyes", "applications-games"],
    "system-software-install": ["system-software-install", "gnome-software"],
}
# Papirus ships each picture at a few sizes; for each target size prefer the nearest at least as big.
src_sizes = [16, 22, 24, 32, 48, 64, 96, 128]


def find(name, size):
    for cand in aliases.get(name, [name]):
        for s in sorted(src_sizes, key=lambda s: (s < size, abs(s - size))):
            d = os.path.join(src, f"{s}x{s}")
            if not os.path.isdir(d):
                continue
            for ctx in sorted(os.listdir(d)):
                p = os.path.join(d, ctx, cand + ".svg")
                if os.path.exists(p):
                    return os.path.realpath(p)
    return None


def render(svg, size, out):
    handle = Rsvg.Handle.new_from_file(svg)
    surface = cairo.ImageSurface(cairo.FORMAT_ARGB32, size, size)
    ctx = cairo.Context(surface)
    rect = Rsvg.Rectangle()
    rect.x, rect.y, rect.width, rect.height = 0, 0, size, size
    handle.render_document(ctx, rect)
    surface.write_to_png(out)


# The Oxygen theme's names (what Vela uses), plus what the Lumen panel's menu shows.
extra = ["applications-graphics", "internet-web-browser", "utilities-system-monitor", "preferences-system"]
names = sorted(set(f[:-4] for f in os.listdir(os.path.join(oxygen, "48x48")) if f.endswith(".png")) | set(extra))
missing = []
for size in sizes:
    os.makedirs(os.path.join(dest, f"{size}x{size}"), exist_ok=True)
    for name in names:
        svg = find(name, size)
        if svg is None:
            missing.append((name, size))
            continue
        render(svg, size, os.path.join(dest, f"{size}x{size}", name + ".png"))
with open(os.path.join(dest, "README"), "w") as f:
    f.write("Papirus icon theme (https://github.com/PapirusDevelopmentTeam/papirus-icon-theme),\n"
            "GPL-3.0, rendered to PNG by tools/papirus.py.\n")
for name, size in missing:
    print(f"not in Papirus: {name} at {size} (Vela falls back to Oxygen)", file=sys.stderr)
print(f"{len(names) * len(sizes) - len(missing)} icons in {dest}")
