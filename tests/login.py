#!/usr/bin/env python3
"""The login screen and what surrounds it, as somebody at the computer would meet it:

- it comes up by itself, and F12 doesn't reach the shell underneath;
- a wrong password is refused, the right one starts Lumen as that person, not as root;
- what they may not do: end root's programs, switch off the machine behind the desktop's back;
- Lock hides the session and takes the password to open again;
- Log Out ends everything the session started and brings the login screen back;
- accounts, passwords and homes are still there after Restart;
- with a password on root, the console asks for it too;
- Shut Down switches the machine off.

    python3 tests/login.py      (OUT=dir saves screenshots there)
"""

import os
import shutil
import sys
import tempfile
import time

from machine import ROOT, Machine, read_png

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


def click(m, x, y):
    m.tablet(x, y, 1)
    m.tablet(x, y, 0)
    time.sleep(0.5)


def keys(m, *names):
    for k in names:
        m.monitor("sendkey " + k, wait=0.1)


def answer(m, command, *exchange):
    start = len(m.output)
    m.type(command + "\r")
    for prompt, reply in exchange:
        deadline = time.time() + 20
        while prompt.encode() not in m.output[start:] and time.time() < deadline:
            m.drain(0.2)
        start = len(m.output)
        m.type(reply + "\r")
    m._wait_for_prompt(30, start)


def processes(m):
    """{name: uid} of everything running."""
    found = {}
    for pid in (m.run("ls /proc") or "").split():
        if pid.isdigit():
            fields = dict(l.split(":\t", 1) for l in (m.run(f"cat /proc/{pid}/status") or "").splitlines() if ":\t" in l)
            if "Name" in fields:
                found[fields["Name"]] = (int(fields["Uid"].split()[0]), int(pid))
    return found


def wait_for(m, name, gone=False, seconds=25):
    deadline = time.time() + seconds
    while time.time() < deadline:
        p = processes(m)
        if (name in p) != gone:
            return p
        time.sleep(0.5)
    return processes(m)


PANEL = (640, 17)          # a spot in Lumen's panel
PANEL_BG = (0x1b, 0x1e, 0x24)
LEAVE = (1260, 17)         # the panel's leaving menu, and its rows
LOCK, LOGOUT, RESTART, SHUTDOWN = ((1150, y) for y in (93, 127, 161, 195))


def desktop_up(m, name):
    return shot(m, name)[PANEL[1]][PANEL[0]] == PANEL_BG


fd, disk = tempfile.mkstemp(suffix=".img")
os.close(fd)
shutil.copyfile(os.path.join(ROOT, "out/disk.img"), disk)
try:
    with Machine(disk=disk, scratch_disk=False, desktop=True) as m:
        time.sleep(4)
        m.drain()
        check("init starts the login screen", "Started the login screen" in m.text(), m.text()[-600:])
        check("and no desktop before somebody logs in", "lumen" not in processes(m))
        m.run("useradd ada")
        answer(m, "passwd ada", ("New password: ", "kite"), ("Again: ", "kite"))
        time.sleep(7)  # the login screen looks for new accounts every few seconds
        before = len(m.output)
        keys(m, "f12", "l", "s", "ret")
        time.sleep(2)
        m.drain()
        check("F12 doesn't lead to the shell under it", b"bin" not in m.output[before:], m.output[before:])
        shot(m, "login-wrong")
        check("a wrong password is refused", "lumen" not in processes(m))

        keys(m, "k", "i", "t", "e", "ret")
        p = wait_for(m, "panel")
        check("the right one starts Lumen, as her", p.get("lumen", (None,))[0] == 1000 and p.get("panel", (None,))[0] == 1000, p)
        time.sleep(3)
        check("the desktop is on the screen", desktop_up(m, "login-desktop"))
        check("her session's folder is hers alone", "drwx------  2 ada " in (m.run("ls -la /run/user/1000") or ""), m.run("ls -la /run/user/1000"))

        # Terminal, from the Apps menu; what's typed in it runs as her.
        click(m, 30, 17)
        click(m, 100, 66)
        wait_for(m, "terminal")
        time.sleep(3)

        def typed(line):
            names = {" ": "spc", "-": "minus", "/": "slash", ".": "dot", ">": "shift-dot", "&": "shift-7", ";": "semicolon"}
            keys(m, *[names.get(c, c) for c in line], "ret")
            time.sleep(1)

        greeter = processes(m)["greeter"][1]
        typed("id > /tmp/who")
        check("a terminal in it is hers", "uid=1000(ada)" in (m.run("cat /tmp/who") or ""), m.run("cat /tmp/who"))
        typed("pwd > /tmp/where")
        check("and starts in her home", (m.run("cat /tmp/where") or "").strip() == "/home/ada", m.run("cat /tmp/where"))
        typed(f"kill -9 {greeter}")
        check("she can't end root's programs", processes(m).get("greeter") == (0, greeter))
        typed("poweroff")
        check("nor switch the machine off with the command", m.qemu.poll() is None and processes(m).get("lumen"))
        typed("spin &")
        check("(a program left running)", "spin" in processes(m))
        shot(m, "login-terminal")

        click(m, *LEAVE)
        shot(m, "login-menu")
        click(m, *LOCK)
        time.sleep(2)
        check("Lock covers the desktop", not desktop_up(m, "login-locked"))
        keys(m, "f12", "l", "s", "ret")
        time.sleep(2)
        click(m, 30, 17)
        check("and stays, whatever is typed or clicked", not desktop_up(m, "login-locked-wrong"))
        keys(m, "k", "i", "t", "e", "ret")
        time.sleep(2)
        check("until her password is given", desktop_up(m, "login-unlocked") and "lumen" in processes(m))

        click(m, *LEAVE)
        click(m, *LOGOUT)
        p = wait_for(m, "lumen", gone=True)
        time.sleep(2)
        p = processes(m)
        left = [n for n, (uid, _) in p.items() if uid == 1000]
        check("Log Out ends everything she started", not left and "greeter" in p, p)
        check("and the login screen is back", not desktop_up(m, "login-again"))

        answer(m, "passwd", ("New password: ", "boss"), ("Again: ", "boss"))
        time.sleep(6)
        keys(m, "k", "i", "t", "e", "ret")
        wait_for(m, "panel")
        time.sleep(3)
        click(m, *LEAVE)
        click(m, *RESTART)
        time.sleep(1)
        check("Restart asks first", m.qemu.poll() is None)
        click(m, *RESTART)
        try:
            m.qemu.wait(20)
        except Exception:
            pass
        check("then restarts (QEMU, told not to reboot, ends)", m.qemu.poll() is not None)

    # The next boot, from the same disk. No shell's prompt this time: root has a password.
    import machine
    plain = machine.Machine._wait_for_prompt
    machine.Machine._wait_for_prompt = lambda self, timeout, start=0: self._until(b"login: ", timeout) if start == 0 else plain(self, timeout, start)
    machine.Machine._until = lambda self, what, timeout: any(what in self.output or (self._read(0.2), False)[1] for _ in range(timeout * 5))
    with Machine(disk=disk, scratch_disk=False, desktop=True) as m:
        time.sleep(5)
        m.drain()
        check("after it, the console asks who you are", m.text().rstrip().endswith("login:"), m.text()[-300:])
        m.type("root\r")
        time.sleep(1)
        m.type("nope\r")
        time.sleep(2.5)
        m.drain()
        check("and refuses a wrong password, from root too", "Login incorrect" in m.text(), m.text()[-300:])
        answer(m, "root", ("Password: ", "boss"))
        check("and takes the right one", (m.run("whoami") or "").strip() == "root", m.text()[-300:])
        check("the account is still there", "ada:x:1000" in (m.run("cat /etc/passwd") or ""))
        check("her home is, and is hers", "ada" in (m.run("ls -la /home/") or ""), m.run("ls -la /home/"))
        keys(m, "k", "i", "t", "e", "ret")
        check("and her password", "lumen" in wait_for(m, "lumen"))
        time.sleep(4)
        click(m, *LEAVE)
        click(m, *SHUTDOWN)
        click(m, *SHUTDOWN)
        try:
            m.qemu.wait(20)
        except Exception:
            pass
        check("Shut Down switches the machine off", m.qemu.poll() is not None)
finally:
    os.unlink(disk)
    shutil.rmtree(tmp)

print(f"{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
