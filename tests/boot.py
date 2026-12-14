#!/usr/bin/env python3
"""Booting: the boot messages ("[  OK  ] ..." for each step, like Linux distributions show), and
what init starts.

- with `text` on the kernel command line, the console and a shell, and no desktop;
- as a user boots, the login screen comes up by itself, and Lumen after logging in;
- "autostart=no" in /root/.config/lumen.conf keeps them from starting;
- with UEFI firmware, Kite's own bootloader does all this as Limine does.

    python3 tests/boot.py      (OUT=dir saves screenshots there)
"""

import os
import re
import shutil
import sys
import tempfile
import time

from machine import ROOT, Machine, read_png

results = []


def check(name, ok, detail=""):
    results.append(ok)
    print(f"{'ok  ' if ok else 'FAIL'}  {name}" + ("" if ok else f"\n      {detail!r}"))


def statuses(text):
    return re.findall(r"\[ *(OK|WARN|FAILED) *\] (.*)", text)


out = os.environ.get("OUT")

with Machine() as m:
    m.drain(1.5)  # init's last lines can come just after the prompt
    log = m.text()
    lines = statuses(log)
    if out:
        m.screenshot(os.path.join(out, "boot-text.png"))
    check("the kernel reports its steps", any(s == "OK" and t.startswith("Memory:") for s, t in lines), lines[:5])
    check("nothing failed", not any(s == "FAILED" for s, _ in lines), [l for l in lines if l[0] == "FAILED"])
    check("the disk and the network come up", any(t.startswith("Mounted /root") for _, t in lines) and any(t.startswith("Network: virtio-net") for _, t in lines), lines)
    check("init is pid 1", any(t == "Started /sbin/init (pid 1)" for _, t in lines), lines)
    check("init starts the shell", any(t.startswith("Started fresh") for _, t in lines), lines)
    check("`text` keeps the desktop off", any("Not starting the login screen" in t and "text" in t for _, t in lines), lines)
    cmdline = m.run("cat /proc/cmdline")
    check("/proc/cmdline has the command line", cmdline is not None and cmdline.strip() == "text", cmdline)


def bar_shown(m):
    path = os.path.join(tempfile.gettempdir(), f"kite-boot-{os.getpid()}.png")
    m.screenshot(path)
    _, _, rows = read_png(path)
    os.unlink(path)
    # The console is a flat color under where the bar goes; the desktop's panel isn't.
    return rows[17][640] != (0x1d, 0x21, 0x29)


# Two boots from one copy of the disk: the setting from the first is there in the second.
fd, disk = tempfile.mkstemp(suffix=".img")
os.close(fd)
shutil.copyfile(os.path.join(ROOT, "out/disk.img"), disk)
try:
    with Machine(disk=disk, scratch_disk=False, desktop=True) as m:
        # The splash is up until the login screen shows its wallpaper (which takes a few seconds to
        # decode under emulation): the kite's blue lower right panel.
        path = os.path.join(tempfile.gettempdir(), f"kite-splash-{os.getpid()}.png")
        m.screenshot(path)
        _, _, rows = read_png(path)
        if out:
            shutil.copyfile(path, os.path.join(out, "boot-splash.png"))
        os.unlink(path)
        panel = rows[800 // 2 - 80 - 10][1280 // 2 + 10]
        check("booting to the desktop shows the splash", panel == (0x2f, 0x6f, 0xc0), panel)
        m.drain(1.5)  # init's last lines can come just after the prompt
        lines = statuses(m.text())
        check("booting normally starts the login screen", any(t.startswith("Started the login screen") for _, t in lines), lines)
        check("and logging in, Lumen", m.log_in())
        if out:
            m.screenshot(os.path.join(out, "boot-desktop.png"))
        check("and it's on the screen", bar_shown(m))
        m.run("mkdir -p /root/.config; echo autostart=no >> /root/.config/lumen.conf")
    with Machine(disk=disk, scratch_disk=False, desktop=True) as m:
        m.drain(1.5)
        lines = statuses(m.text())
        check("switched off in its settings, it isn't started", any("Not starting the login screen" in t for _, t in lines)
              and not any(t.startswith("Started the login screen") for _, t in lines), lines)
finally:
    os.unlink(disk)

print(f"{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
