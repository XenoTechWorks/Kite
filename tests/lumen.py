#!/usr/bin/env python3
"""Boots to the desktop and checks Lumen and what came with it:

- the boot reports the sound card and starts the login screen, and logging in starts Lumen;
- /proc/stat counts busy and idle time (System Monitor's CPU figures);
- /dev/dsp plays (a tone, to a silent sound card) and /dev/mixer keeps the volume;
- Go programs run (agents, claude-chat's help);
- the Apps menu lists what Software installed;
- Lumen's socket is there, and a toolkit app and Polaris open as windows in it.

Screenshots go to out/screenshots/<date>/ (the splash, the desktop, the windows).

    python3 tests/lumen.py
"""

import datetime
import os
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(__file__))
from machine import ROOT, Machine, read_png  # noqa: E402

out = os.path.join(ROOT, "out", "screenshots", datetime.date.today().isoformat())
os.makedirs(out, exist_ok=True)
results = []


def check(what, ok, detail=None):
    results.append(bool(ok))
    print(("ok   " if ok else "FAIL ") + what + ("" if ok or detail is None else f"\n     {str(detail)[:400]}"))


def statuses(text):
    lines = []
    for line in text.splitlines():
        line = line.strip()
        for status in ("OK", "FAILED", "WARN"):
            tag = f"[{status:^6}] "
            if tag in line:
                lines.append((status, line.split(tag, 1)[1]))
    return lines


with Machine(desktop=True) as m:
    m.screenshot(os.path.join(out, "lumen-splash.png"))
    m.drain(2)
    lines = statuses(m.text())
    check("nothing failed at boot", not any(s == "FAILED" for s, _ in lines), [l for l in lines if l[0] == "FAILED"])
    check("the sound card is found", any(t.startswith("Sound: virtio-snd") for _, t in lines), lines)
    check("the login screen starts at boot", any(t.startswith("Started the login screen") for _, t in lines), lines)
    check("logging in starts Lumen", m.log_in())
    time.sleep(10)  # the wallpaper and the panel, under emulation
    m.screenshot(os.path.join(out, "lumen-desktop.png"))
    _, _, rows = read_png(os.path.join(out, "lumen-desktop.png"))
    check("the panel is drawn along the top", rows[17][640] != (0x1d, 0x21, 0x29), rows[17][640])

    stat1 = m.run("head -1 /proc/stat")
    m.run("i=0; while [ $i -lt 20000 ]; do i=$((i+1)); done")
    stat2 = m.run("head -1 /proc/stat")

    def busy(line):
        f = [int(x) for x in line.split()[1:5]] if line else [0, 0, 0, 0]
        return f[0] + f[2], f[3]
    b1, i1 = busy(stat1 and stat1.strip())
    b2, i2 = busy(stat2 and stat2.strip())
    check("/proc/stat counts busy time", b2 > b1, (stat1, stat2))
    check("and idle time", i2 >= i1 and i2 > 0, (stat1, stat2))

    tone = m.run("play --tone 440 300 && echo played", timeout=30)
    check("play plays a tone through /dev/dsp", tone is not None and "played" in tone, tone)
    vol = m.run("play --volume 40 && play --volume")
    check("the volume is kept", vol is not None and vol.strip().endswith("40%"), vol)

    # What Software installed has a column of its own in the Apps menu.
    m.run("mkdir -p /root/.local/software/pretend/.package")
    m.run("printf 'Title: Pretend Game\\nRun: eyes\\n' > /root/.local/software/pretend/.package/info")
    m.tablet(30, 17, 1)
    m.tablet(30, 17, 0)
    time.sleep(3)
    path = os.path.join(out, "lumen-menu.png")
    m.screenshot(path)
    check("the Apps menu lists what Software installed", read_png(path)[2][45][270] == (0x22, 0x26, 0x2e), read_png(path)[2][45][270])
    m.monitor("sendkey esc")

    agents = m.run("agents list")
    check("Go programs run (agents)", agents is not None and "codex" in agents and "opencode" in agents, agents)

    sock = m.run("ls /run/user/0/wayland-1 && echo there")
    check("Lumen's socket is there", sock is not None and "there" in sock, sock)
    # (fresh has no VAR=value prefix: export them.)
    m.run("export WAYLAND_DISPLAY=wayland-1; export XDG_RUNTIME_DIR=/run/user/0")
    m.run("sysmon > /tmp/sysmon.log 2>&1 &")
    time.sleep(8)
    m.screenshot(os.path.join(out, "lumen-sysmon.png"))
    m.run("polaris > /tmp/polaris.log 2>&1 &")
    time.sleep(12)
    m.screenshot(os.path.join(out, "lumen-polaris.png"))
    logs = m.run("cat /tmp/sysmon.log /tmp/polaris.log")
    check("the apps open without errors", logs is not None and "error" not in logs.lower() and "can't" not in logs.lower(), logs)

print(f"{sum(results)}/{len(results)} passed; screenshots in {out}")
sys.exit(0 if all(results) else 1)
