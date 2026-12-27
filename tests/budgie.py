#!/usr/bin/env python3
"""Budgie's panel (Software's "budgie" package) in Lumen:

- `pkg get budgie` installs it, with GTK, D-Bus, dconf and libpeas;
- budgie-panel puts its panel along the bottom of the screen, and keeps running;
- it finds its settings schemas, applets and introspection files;
- GLib's gio-launch-desktop, which its launchers start apps through, is installed.

The screenshot goes to out/screenshots/<date>/budgie-panel.png. Needs out/software
(software/build-in-container.sh).

    python3 tests/budgie.py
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


def bottom_changed(a, b, rows=40):
    """The share of pixels in the bottom `rows` rows that differ between two screenshots."""
    _, _, ra = read_png(a)
    _, _, rb = read_png(b)
    total = diff = 0
    for row_a, row_b in zip(ra[-rows:], rb[-rows:]):
        for pa, pb in zip(row_a, row_b):
            total += 1
            diff += pa != pb
    return diff / max(total, 1)


# What would mean the panel is missing a piece of itself. (Services Kite doesn't have yet, like
# UPower and AccountsService, only get warnings: the applets that need them stay hidden.)
TROUBLE = ("is not installed", "Typelib file for namespace", "cannot open shared object",
           "Failed to load module", "Segmentation", "Aborted")

with Machine(desktop=True, software=True) as m:
    check("logging in starts Lumen", m.log_in())
    got = m.run("pkg get budgie", timeout=900)
    check("pkg get installs Budgie and what it needs", got is not None and "Installed budgie." in got, got)
    # Its launchers (Terminal, the menu) start apps through GLib's helper, where libgio looks.
    gio = m.run("/usr/lib/x86_64-linux-gnu/glib-2.0/gio-launch-desktop echo launched")
    check("GLib's gio-launch-desktop is there to start apps", gio is not None and gio.strip() == "launched", gio)

    # The serial console's shell isn't started by Lumen: give it what Lumen gives apps.
    for var in ("WAYLAND_DISPLAY=wayland-1", "XDG_RUNTIME_DIR=/run/user/0", "GDK_BACKEND=wayland",
                "GSK_RENDERER=cairo", "NO_AT_BRIDGE=1", "GTK_A11Y=none",
                "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/0/bus"):
        m.run(f"export {var}")

    before = os.path.join(out, "budgie-before.png")
    m.screenshot(before)
    m.run("budgie-panel > /tmp/budgie-panel.log 2>&1 &")
    time.sleep(60)  # the panel, its applets and GTK starting under emulation
    shot = os.path.join(out, "budgie-panel.png")
    m.screenshot(shot)
    share = bottom_changed(before, shot)
    check("budgie-panel puts its panel along the bottom", share > 0.3, f"{share:.1%} of the bottom changed")
    jobs = m.run("jobs")
    log = m.run("cat /tmp/budgie-panel.log", timeout=30)
    check("budgie-panel keeps running", jobs is not None and any("Running" in l and "budgie-panel" in l for l in jobs.splitlines()),
          (jobs, log))
    check("it finds its schemas, applets and typelibs", log is not None and not any(t in log for t in TROUBLE), log)
    faults = [l for l in m.text().splitlines() if "[kernel]" in l and ("syscall" in l or "fault" in l)]
    check("the kernel has everything it asks for", not faults, "\n".join(faults))

print(f"{sum(results)}/{len(results)} passed; screenshot in {out}")
sys.exit(0 if all(results) else 1)
