#!/usr/bin/env python3
"""An administrator's things from an ordinary account, in the desktop: `admin` asks for the
person's own password in a window and runs a program as root (sudo does the checking).

- a wrong password is refused, the right one runs the program as root;
- Escape cancels, and nothing runs;
- Settings' Unlock opens Settings as root, and "Your password" there is still the person's;
- somebody who isn't an administrator is told so.

    python3 tests/admin.py      (OUT=dir saves screenshots there)
"""

import os
import shutil
import sys
import tempfile
import time

from machine import Machine

results = []
out = os.environ.get("OUT")
tmp = tempfile.mkdtemp()


def check(name, ok, detail=""):
    results.append(bool(ok))
    print(f"{'ok  ' if ok else 'FAIL'}  {name}" + ("" if ok else f"\n      {str(detail)[:600]!r}"), flush=True)


def shot(m, name):
    m.screenshot(os.path.join(out or tmp, name + ".png"))


def keys(m, *names):
    for k in names:
        m.monitor("sendkey " + k, wait=0.1)


def account(m, name, *options):
    m.run(" ".join(("useradd", *options, name)))
    m.type(f"passwd {name}\r")
    for _ in range(2):
        time.sleep(1.5)
        m.type("kite\r")
    time.sleep(2)
    m.drain()


def processes(m):
    """[(name, uid)] of everything running."""
    found = []
    for pid in (m.run("ls /proc") or "").split():
        if pid.isdigit():
            fields = dict(l.split(":\t", 1) for l in (m.run(f"cat /proc/{pid}/status") or "").splitlines() if ":\t" in l)
            if "Name" in fields:
                found.append((fields["Name"], int(fields["Uid"].split()[0])))
    return found


def wait_for(m, *wanted, seconds=30):
    deadline = time.time() + seconds
    while time.time() < deadline:
        if wanted in (p := processes(m)):
            return p
        time.sleep(0.5)
    return processes(m)


def as_person(m, name, command):
    """Runs a command in the background as `name`, in ada's desktop."""
    m.run(f"echo '{command}' > /tmp/do.sh; chmod 755 /tmp/do.sh")
    m.type(f"su {name}\r")
    time.sleep(1.5)
    m.run("export XDG_RUNTIME_DIR=/run/user/1000")
    m.run("export WAYLAND_DISPLAY=wayland-1")
    m.run("sh /tmp/do.sh 2>/tmp/said-" + name + " &")
    m.run("exit")
    time.sleep(4)


UNLOCK = (1103, 566)  # the button, in Settings' window where Lumen first puts it

fd, disk = tempfile.mkstemp(suffix=".img")
os.close(fd)
os.truncate(disk, 64 * 1024 * 1024)  # empty: accounts from out/disk.img would be in the way
try:
    with Machine(disk=disk, scratch_disk=False, desktop=True) as m:
        account(m, "ada", "-G", "wheel")
        account(m, "ben")
        time.sleep(6)  # the login screen looks for new accounts every few seconds
        keys(m, "k", "i", "t", "e", "ret")
        check("ada logs in", ("panel", 1000) in wait_for(m, "panel", 1000), processes(m))
        time.sleep(3)

        as_person(m, "ada", "admin sh -c \"whoami > /tmp/ran\"")
        shot(m, "admin-asks")
        keys(m, "n", "o", "ret")
        time.sleep(3)
        shot(m, "admin-wrong")
        said = m.run("cat /tmp/ran")
        check("a wrong password doesn't run it", "No such file" in (said or ""), said)
        keys(m, "k", "i", "t", "e", "ret")
        time.sleep(3)
        said = m.run("cat /tmp/ran")
        check("the right one does, as root", said == "root", (said, m.run("cat /tmp/said-ada")))

        m.run("rm /tmp/ran")
        as_person(m, "ada", "admin sh -c \"whoami > /tmp/ran\"")
        keys(m, "esc")
        time.sleep(2)
        said = m.run("cat /tmp/said-ada")
        check("Escape cancels it", said == "admin: cancelled" and "No such file" in (m.run("cat /tmp/ran") or ""), said)

        as_person(m, "ada", "settings")
        shot(m, "admin-settings")
        m.tablet(*UNLOCK, 1)
        m.tablet(*UNLOCK, 0)
        p = wait_for(m, "admin", 1000)
        check("Unlock in Settings asks", ("admin", 1000) in p, p)
        time.sleep(2)
        shot(m, "admin-unlock")
        keys(m, "k", "i", "t", "e", "ret")
        p = wait_for(m, "settings", 0)
        check("and opens it as root", ("settings", 0) in p and ("settings", 1000) not in p, p)
        time.sleep(2)
        shot(m, "admin-unlocked")

        def hashes():
            return dict(l.split(":")[:2] for l in (m.run("cat /etc/shadow") or "").splitlines() if ":" in l)

        before = hashes()
        for at in ((1059, 384), (1063, 426)):  # New, Again
            m.tablet(*at, 1)
            m.tablet(*at, 0)
            time.sleep(0.5)
            keys(m, "n", "e", "w")
        m.tablet(1165, 468, 1)
        m.tablet(1165, 468, 0)
        time.sleep(4)
        shot(m, "admin-password")
        after = hashes()
        check("the password changed there is hers, not root's", after.get("ada") != before.get("ada")
              and after.get("root") == before.get("root") and len(after) == len(before), (before, after))

        m.run("chmod 711 /run/user/1000")  # (ben is no guest of her session otherwise)
        m.run("chmod 777 /run/user/1000/wayland-1")
        as_person(m, "ben", "admin sh -c \"whoami > /tmp/ran\"")
        shot(m, "admin-ben")
        keys(m, "ret")
        keys(m, "esc")
        time.sleep(2)
        m.run("killall admin")
        check("ben, who isn't an administrator, can't", "No such file" in (m.run("cat /tmp/ran") or ""), m.run("cat /tmp/said-ben"))
finally:
    os.unlink(disk)
    shutil.rmtree(tmp)

print(f"{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
