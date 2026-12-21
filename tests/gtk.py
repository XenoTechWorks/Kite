#!/usr/bin/env python3
"""GTK 3 and GTK 4, side by side (Software's "gtk" package), in Lumen:

- `pkg get gtk gtk3-demo gtk4-demo` installs them, with the libraries they bring;
- gtk3-demo (GTK 3) and gtk4-demo (GTK 4) each open a window, and keep running;
- neither complains about a missing settings schema, image loader or theme.

Screenshots go to out/screenshots/<date>/ (gtk3-demo.png, gtk4-demo.png). Needs out/software
(software/build-in-container.sh).

    python3 tests/gtk.py
"""

import datetime
import os
import sys
import time

sys.path.insert(0, os.path.dirname(__file__))
from machine import ROOT, Machine, read_png  # noqa: E402

out = os.path.join(ROOT, "out", "screenshots", datetime.date.today().isoformat())
os.makedirs(out, exist_ok=True)
results = []


def check(what, ok, detail=None):
    results.append(bool(ok))
    print(("ok   " if ok else "FAIL ") + what + ("" if ok or detail is None else f"\n     {str(detail)[:1500]}"))


def changed(a, b):
    """The share of pixels that differ between two screenshots."""
    _, _, ra = read_png(a)
    _, _, rb = read_png(b)
    total = diff = 0
    for row_a, row_b in zip(ra, rb):
        for pa, pb in zip(row_a, row_b):
            total += 1
            diff += pa != pb
    return diff / max(total, 1)


# What would mean GTK is missing a piece of itself.
TROUBLE = ("No GSettings schemas", "is not installed", "Could not load a pixbuf", "Unable to locate theme engine",
           "Failed to open display", "cannot open shared object", "Segmentation", "Aborted")

with Machine(desktop=True, software=True) as m:
    check("logging in starts Lumen", m.log_in())
    got = m.run("pkg get gtk gtk3-demo gtk4-demo", timeout=600)
    check("pkg get installs GTK and the two demos", got is not None and got.count("Installed ") == 3, got)

    # The serial console's shell isn't started by Lumen: give it what Lumen gives apps.
    for var in ("WAYLAND_DISPLAY=wayland-1", "XDG_RUNTIME_DIR=/run/user/0", "GDK_BACKEND=wayland",
                "GSK_RENDERER=cairo", "NO_AT_BRIDGE=1", "GTK_A11Y=none"):
        m.run(f"export {var}")

    before = os.path.join(out, "gtk-before.png")
    m.screenshot(before)
    for demo in ("gtk3-demo", "gtk4-demo"):
        m.run(f"{demo} > /tmp/{demo}.log 2>&1 &")
        time.sleep(40)  # GTK starting under emulation, drawing with the processor
        shot = os.path.join(out, f"{demo}.png")
        m.screenshot(shot)
        share = changed(before, shot)
        check(f"{demo} opens a window", share > 0.05, f"{share:.1%} of the screen changed")
        jobs = m.run("jobs")
        log = m.run(f"cat /tmp/{demo}.log")
        check(f"{demo} keeps running", jobs is not None and any("Running" in l and demo in l for l in jobs.splitlines()),
              (jobs, log))
        check(f"{demo} finds its schemas, loaders and theme", log is not None and not any(t in log for t in TROUBLE), log)
        before = shot

print(f"{sum(results)}/{len(results)} passed; screenshots in {out}")
sys.exit(0 if all(results) else 1)
