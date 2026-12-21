#!/usr/bin/env python3
"""The first screen of the ISO, on a computer with one empty disk: "Try Kite" or "Install Kite".

- it's there, as long as nobody has an account, and the keyboard and the pointer work it;
- Install Kite opens the installer over it; clicking beside the installer doesn't start anything,
  and when the installer is closed the choice is back;
- Try Kite starts Lumen, without a password;
- with an account made, it's the login screen as always.

    python3 tests/welcome.py      (OUT=dir saves screenshots there)
"""

import os
import shutil
import sys
import tempfile
import time

from machine import Machine, read_png

results = []
out = os.environ.get("OUT")
tmp = tempfile.mkdtemp()


def check(name, ok, detail=""):
    results.append(bool(ok))
    print(f"{'ok  ' if ok else 'FAIL'}  {name}" + ("" if ok else f"\n      {str(detail)[:600]!r}"), flush=True)


def shot(m, name):
    path = os.path.join(out or tmp, name + ".png")
    m.screenshot(path)
    return read_png(path)[2]


def click(m, at):
    m.tablet(*at, 1)
    m.tablet(*at, 0)
    time.sleep(0.7)


def processes(m):
    """{name: pid} of everything running."""
    found = {}
    for pid in (m.run("ls /proc") or "").split():
        if pid.isdigit():
            for line in (m.run(f"cat /proc/{pid}/status") or "").splitlines():
                if line.startswith("Name:\t"):
                    found[line[6:]] = pid
    return found


def wait_for(m, name, gone=False, seconds=30):
    deadline = time.time() + seconds
    while time.time() < deadline:
        p = processes(m)
        if (name in p) != gone:
            return p
        time.sleep(0.5)
    return processes(m)


# The card is 340x296, in the middle of the 1280x800 screen, 40 down.
TRY, INSTALL, BESIDE = (640, 418), (640, 508), (100, 600)
INSTALLER_SPOT = (360, 120)  # in the installer's window, outside the card


fd, disk = tempfile.mkstemp(suffix=".img")
os.close(fd)
os.truncate(disk, 1024 * 1024 * 1024)
try:
    with Machine(disk=disk, scratch_disk=False, desktop=True) as m:
        wait_for(m, "greeter")
        time.sleep(4)
        first = shot(m, "welcome")
        check("two buttons: Try Kite has the color, Install Kite doesn't",
              first[TRY[1]][TRY[0] - 120] != first[INSTALL[1]][INSTALL[0] - 120])

        m.monitor("sendkey tab")
        m.monitor("sendkey ret")
        p = wait_for(m, "install")
        check("Tab and Enter open the installer", "install" in p and "lumen" not in p, p)
        time.sleep(3)
        over = shot(m, "welcome-installer")
        check("its window is over the screen", over[INSTALLER_SPOT[1]][INSTALLER_SPOT[0]] != first[INSTALLER_SPOT[1]][INSTALLER_SPOT[0]])
        click(m, BESIDE)
        m.monitor("sendkey ret")
        time.sleep(2)
        p = processes(m)
        check("a click beside it and Enter don't start the desktop", "lumen" not in p and "install" in p, p)
        m.run(f"kill {p.get('install')}")
        p = wait_for(m, "install", gone=True)
        time.sleep(1.5)
        back = shot(m, "welcome-back")
        check("with the installer closed, the choice is back", "install" not in p
              and back[INSTALLER_SPOT[1]][INSTALLER_SPOT[0]] == first[INSTALLER_SPOT[1]][INSTALLER_SPOT[0]], p)
        click(m, INSTALL)
        p = wait_for(m, "install")
        check("a click on Install Kite opens it too", "install" in p, p)
        m.run(f"kill {p.get('install')}")
        wait_for(m, "install", gone=True)
        time.sleep(1.5)

        click(m, TRY)
        p = wait_for(m, "panel")
        check("Try Kite starts Lumen", "lumen" in p and "panel" in p, p)
        time.sleep(3)
        shot(m, "welcome-desktop")
        m.run(f"kill {p.get('lumen')}")
        wait_for(m, "lumen", gone=True)
        time.sleep(2)
        again = shot(m, "welcome-again")
        check("and after it, the choice again", again[TRY[1]][TRY[0] - 120] == first[TRY[1]][TRY[0] - 120])

        m.run("useradd ada")
        m.type("passwd ada\r")
        for _ in range(2):
            time.sleep(1.5)
            m.type("kite\r")
        time.sleep(8)  # the login screen looks for new accounts every few seconds
        m.drain()
        login = shot(m, "welcome-login")
        check("with an account, it's the login screen", login[TRY[1]][TRY[0] - 120] != first[TRY[1]][TRY[0] - 120])
        m.monitor("sendkey right")  # from root, who was in last, to her
        m.monitor("sendkey ret")
        time.sleep(3)
        check("which wants her password", "lumen" not in processes(m))
finally:
    os.unlink(disk)
    shutil.rmtree(tmp)

print(f"{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
