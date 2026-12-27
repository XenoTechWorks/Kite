#!/usr/bin/env python3
"""Firefox (Software's "firefox" package, Mozilla's own build) in Lumen, used as a person would:

- `pkg get firefox` installs it, with GTK and D-Bus;
- it opens a window and keeps running, its tab processes inside Firefox's sandbox (seccomp, their
  own namespaces) without crashing;
- it shows a page served from this machine;
- a click on the page's button reaches the page, whose JavaScript turns it green;
- a key pressed reaches it too: K turns it blue.

The page is served here (the guest reaches this machine at 10.0.2.2), so no outside website is
needed. Screenshots go to out/screenshots/<date>/firefox-*.png. Needs out/software
(software/build-in-container.sh). Firefox takes a while to start and draw under QEMU: with
KITE_KVM=1 (and KITE_MEM=4G, KITE_SMP=4) it takes a few minutes, without KVM much longer.

    KITE_KVM=1 KITE_MEM=4G KITE_SMP=4 python3 tests/firefox.py
"""

import datetime
import functools
import http.server
import os
import sys
import tempfile
import threading
import time

sys.path.insert(0, os.path.dirname(__file__))
from machine import ROOT, Machine, read_png  # noqa: E402

out = os.path.join(ROOT, "out", "screenshots", datetime.date.today().isoformat())
os.makedirs(out, exist_ok=True)
results = []


def check(what, ok, detail=None):
    results.append(bool(ok))
    print(("ok   " if ok else "FAIL ") + what + ("" if ok or detail is None else f"\n     {str(detail)[:1500]}"))


# Where the page's button is: the toolbar ends about 150 pixels down the screen (with Firefox
# maximized at 1280x800), and the button sits at (40, 400) in the page.
BUTTON = (190, 150 + 475)
MAGENTA, GREEN, BLUE = (255, 0, 255), (0, 200, 0), (0, 0, 255)
PAGE = """<!DOCTYPE html>
<html><head><title>Kite test page</title>
<style>
  html, body { margin: 0; height: 100%; background: rgb(255, 0, 255); }
  button { position: absolute; left: 40px; top: 400px; width: 300px; height: 150px; font-size: 24px; }
</style></head>
<body>
<button id="b">Turn green</button>
<script>
  document.getElementById("b").addEventListener("click", () => { document.body.style.background = "rgb(0, 200, 0)"; });
  document.addEventListener("keydown", (e) => { if (e.key === "k") document.body.style.background = "rgb(0, 0, 255)"; });
</script>
</body></html>
"""


def share(path, color, tolerance=12):
    """The share of the page area (below the toolbar) that's `color`."""
    _, _, rows = read_png(path)
    area = rows[160:780]
    total = hits = 0
    for row in area:
        for px in row[::4]:
            total += 1
            hits += all(abs(a - b) <= tolerance for a, b in zip(px, color))
    return hits / max(total, 1)


def serve_page():
    """Serves PAGE on a free port of this machine. (server, port)"""
    folder = tempfile.mkdtemp(prefix="kite-firefox-")
    with open(os.path.join(folder, "index.html"), "w") as f:
        f.write(PAGE)

    class Quiet(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *args):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Quiet, directory=folder))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server, server.server_address[1]


def click(m, x, y):
    m.tablet(x, y)
    m.tablet(x, y, 1)
    m.tablet(x, y, 0)


def wait_for(m, name, color, at_least, timeout):
    """Screenshots until `color` covers `at_least` of the page, or `timeout` seconds pass. The share."""
    deadline = time.time() + timeout
    shot = os.path.join(out, f"firefox-{name}.png")
    while True:
        m.screenshot(shot)
        got = share(shot, color)
        if got >= at_least or time.time() > deadline:
            return got
        time.sleep(5)


server, port = serve_page()
with Machine(desktop=True, software=True) as m:
    check("logging in starts Lumen", m.log_in())
    got = m.run("pkg get firefox", timeout=900)
    check("pkg get installs Firefox and what it needs", got is not None and "Installed firefox." in got, got)

    # The serial console's shell isn't started by Lumen: give it what Lumen gives apps.
    for var in ("WAYLAND_DISPLAY=wayland-1", "XDG_RUNTIME_DIR=/run/user/0", "GDK_BACKEND=wayland",
                "NO_AT_BRIDGE=1", "GTK_A11Y=none", "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/0/bus"):
        m.run(f"export {var}")
    start = len(m.text())
    m.run(f"firefox http://10.0.2.2:{port}/ > /tmp/firefox.log 2>&1 &")

    # A first start shows a welcome dialog over the page: its button is in the middle.
    shown = wait_for(m, "page", MAGENTA, 0.3, 240)
    if shown < 0.6:
        click(m, 640, 360)
        shown = wait_for(m, "page", MAGENTA, 0.6, 60)
    check("Firefox opens a window and shows the page", shown >= 0.6, f"{shown:.0%} of the page area is the page's color")

    click(m, *BUTTON)
    green = wait_for(m, "clicked", GREEN, 0.6, 60)
    check("a click on the page's button runs its JavaScript", green >= 0.6, f"{green:.0%} green")

    m.monitor("sendkey k")
    blue = wait_for(m, "key", BLUE, 0.6, 60)
    check("a key pressed reaches the page", blue >= 0.6, f"{blue:.0%} blue")

    jobs = m.run("jobs")
    check("Firefox keeps running", jobs is not None and "Running" in jobs and "firefox" in jobs, jobs)
    log = m.run("cat /tmp/firefox.log", timeout=120) or ""
    kernel = [line for line in m.text()[start:].splitlines() if "[kernel]" in line and "fault" in line]
    crashed = [line for line in log.splitlines() if "exited on signal" in line or "Sandbox is disabled" in line]
    check("its sandboxed processes don't crash", not crashed and not any("firefox" in k or "Web Content" in k for k in kernel), crashed + kernel)

server.shutdown()
print(f"{sum(results)}/{len(results)} passed; screenshots in {out}")
sys.exit(0 if all(results) else 1)
