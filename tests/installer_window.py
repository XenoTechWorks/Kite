#!/usr/bin/env python3
"""The installer's window, step by step, as a person would go through it: with the pointer and
the keyboard, on a blank second disk.

- Welcome, then the disk (the only one it may use is chosen already);
- the account: two passwords that differ are caught, mended with Backspace (which once lost
  letters after a click), and the user name follows the full name;
- the time zone: typing "paris" leaves Europe / Paris, chosen, with the time there;
- the summary says what's on the disk and won't go on until the box is ticked;
- it installs and says so, and the installed system has the account and the time zone.

    python3 tests/installer_window.py
"""

import os
import sys
import tempfile
import time

from machine import Machine, read_png

results = []


def check(name, ok, detail=""):
    results.append(ok)
    print(f"{'ok  ' if ok else 'FAIL'}  {name}" + ("" if ok else f"\n      {detail!r}"))


# The window is 600x500, in the middle of the 1280x800 screen: its content starts at (340, 97).
NEXT = (882, 557)
FULL_NAME, USER_NAME, PASSWORD, AGAIN = (640, 205), (640, 249), (640, 293), (640, 337)
ERASE_BOX = (373, 484)


def click(m, at):
    m.tablet(*at)
    m.tablet(*at, 1)
    m.tablet(*at, 0)
    time.sleep(0.6)


def keys(m, text):
    names = {" ": "spc", "/": "slash"}
    for c in text:
        m.monitor(f"sendkey shift-{c.lower()}" if c.isupper() else f"sendkey {names.get(c, c)}", wait=0.08)
    time.sleep(0.5)


def screen(m, name):
    path = os.path.join(os.environ.get("OUT", tmp), f"installer-{name}.png")
    m.screenshot(path)
    return read_png(path)[2]


def text_at(rows, y, x0=364, x1=916):
    """How many light pixels a row of the window has between x0 and x1 (text being there)."""
    return sum(1 for x in range(x0, x1) if sum(rows[y][x][:3]) > 350)


fd, target = tempfile.mkstemp(suffix=".img")
os.close(fd)
os.truncate(target, 1024 * 1024 * 1024)
tmp = tempfile.mkdtemp()
try:
    with Machine(extra_disks=[target]) as m:
        m.run("install 2>/tmp/install.err &")
        time.sleep(5)
        welcome = screen(m, "welcome")
        check("the window opens on its welcome", text_at(welcome, 135) > 0)
        click(m, NEXT)
        click(m, NEXT)  # the disk: vdb, the only one it may use
        keys(m, "Ana Lima")  # the full name has the keyboard
        click(m, PASSWORD)
        keys(m, "secret")
        click(m, AGAIN)
        keys(m, "secrex")
        click(m, NEXT)
        mismatch = screen(m, "account")
        check("two passwords that differ are caught", text_at(mismatch, 373) > 0)
        click(m, AGAIN)
        m.monitor("sendkey backspace")
        keys(m, "t")
        click(m, NEXT)
        zones = screen(m, "zones")
        check("then it goes on to the time zone", zones[135] != mismatch[135])
        keys(m, "paris")
        paris = screen(m, "paris")
        check("searching leaves one zone, chosen (highlighted)", paris[223][800] != paris[300][800]
              and paris[257][800] == paris[300][800])
        click(m, NEXT)
        click(m, NEXT)  # Install, without ticking the box
        unticked = screen(m, "summary")
        check("it won't install until the box is ticked", text_at(unticked, 514) > 0)
        click(m, ERASE_BOX)
        click(m, NEXT)
        deadline = time.time() + 300
        while time.time() < deadline:
            time.sleep(3)
            done = screen(m, "done")
            if text_at(done, 556, 800, 916) > 0 and text_at(done, 556, 700, 790) > 0:  # Later, Restart Now
                break
        check("it installs and says so, offering to restart", time.time() < deadline)
        err = m.run("cat /tmp/install.err")
        check("nothing went wrong", err == "", err)

    with Machine(uefi_disk=target, account=("ana", "secret")) as m:
        passwd = m.run("cat /etc/passwd")
        check("the installed system has the account", passwd is not None
              and "ana:x:1000:1000:Ana Lima:/home/ana:/bin/fresh" in passwd, passwd)
        zone = m.run("cat /etc/timezone")
        check("and the time zone", zone == "Europe/Paris", zone)
finally:
    os.unlink(target)
    for name in os.listdir(tmp):
        os.unlink(os.path.join(tmp, name))
    os.rmdir(tmp)

print(f"{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
