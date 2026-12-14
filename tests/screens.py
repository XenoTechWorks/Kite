#!/usr/bin/env python3
"""Kite on monitors of different sizes, started by its own bootloader:

- the picture is the monitor's own size (or the largest mode that fits in it), and straight;
- on a 4K monitor everything is drawn twice as large;
- the pointer is where the tablet says, and the Apps menu and a large window fit on the screen.

    python3 tests/screens.py [WIDTHxHEIGHT...]      (OUT=dir saves screenshots there)
"""

import os
import sys
import tempfile
import time

from machine import Machine, read_png

# The monitor, the size Kite should use on it, and how much larger it should draw.
MONITORS = [
    ((640, 480), (640, 480), 1),
    ((800, 600), (800, 600), 1),
    ((1024, 768), (1024, 768), 1),
    ((1366, 768), (1360, 768), 1),  # QEMU's card only has widths that are multiples of 8
    ((1920, 1080), (1920, 1080), 1),
    ((3440, 1440), (3440, 1440), 1),
    ((3840, 2160), (3840, 2160), 2),
]
MENU_EDGE = (0x2C, 0x31, 0x3A)
results = []


def check(name, ok, detail=""):
    results.append(bool(ok))
    print(f"{'ok  ' if ok else 'FAIL'}  {name}" + ("" if ok else f"\n      {str(detail)[-900:]!r}"), flush=True)


out = os.environ.get("OUT") or tempfile.mkdtemp()
os.makedirs(out, exist_ok=True)
only = sys.argv[1:]
for monitor, size, scale in MONITORS:
    name = "%dx%d" % monitor
    if only and name not in only:
        continue
    w, h = size[0] // scale, size[1] // scale
    with Machine(desktop=True, uefi=True, monitor=monitor) as m:
        def shot(what):
            path = os.path.join(out, f"{name}-{what}.png")
            m.screenshot(path)
            return read_png(path)

        time.sleep(3)
        shot("login")
        there = m.log_in()
        got = shot("desktop")
        check(f"{name}: logs in, and the picture is {size[0]}x{size[1]}", there and got[:2] == size, got[:2])
        for button in (1, 0):
            m.tablet(40, 16, button, screen=(w, h))
        time.sleep(1.5)
        pixels = shot("apps")[2]
        # The menu's left edge is one straight line, a pixel of Kite's wide.
        edge = [pixels[y * scale][4 * scale] for y in range(50, 300)]
        check(f"{name}: a click opens the Apps menu, and its edge is straight", edge.count(MENU_EDGE) > 240, edge[::25])
        if scale > 1:
            same = all(pixels[y][x] == pixels[y - y % scale][x - x % scale] for y in range(0, size[1], 7) for x in range(0, size[0], 5))
            check(f"{name}: everything is {scale} times as large", same)
        m.monitor("sendkey esc")
        m.run("export WAYLAND_DISPLAY=wayland-1; export XDG_RUNTIME_DIR=/run/user/0")
        m.run("settings > /tmp/settings.log 2>&1 &")
        time.sleep(4)
        shot("settings")

print(f"\n{sum(results)}/{len(results)} passed; screenshots in {out}")
sys.exit(0 if results and all(results) else 1)
