#!/usr/bin/env python3
"""Updating an installed Kite from a newer ISO, with everything of the person's staying.

An installed system gets used (a letter, an account, a changed setting, an app) and made to look
older (a program that's different, a file newer systems don't have). Then, from the ISO:

- a disk without Kite can't be updated;
- the installer's window sees the Kite on the disk and updates it;
- the system's own files are the new ones, the old one's leftovers are gone, the person's things
  are as they were, and the file system is sound;
- when the power goes in the middle of one, doing it again finishes it.

    python3 tests/update.py      (OUT=dir saves screenshots there)
"""

import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import zlib

from machine import Machine, read_png

results = []
tmp = tempfile.mkdtemp()
ANA = ("ana", "secret")


def check(name, ok, detail=""):
    results.append(bool(ok))
    print(f"{'ok  ' if ok else 'FAIL'}  {name}" + ("" if ok else f"\n      {str(detail)[:1500]!r}"), flush=True)


def click(m, at):
    m.tablet(*at)
    m.tablet(*at, 1)
    m.tablet(*at, 0)
    time.sleep(0.8)


def screen(m, name):
    path = os.path.join(os.environ.get("OUT", tmp), f"update-{name}.png")
    m.screenshot(path)
    return read_png(path)[2]


def fsck(disk):
    """e2fsck's answer about the system partition (read only)."""
    table = subprocess.run(["sgdisk", "-p", disk], capture_output=True, text=True).stdout
    first, last = map(int, re.search(r"^\s+2\s+(\d+)\s+(\d+)", table, re.M).groups())
    part = os.path.join(tmp, "system.img")
    with open(disk, "rb") as src, open(part, "wb") as dst:
        src.seek(first * 512)
        left = (last - first + 1) * 512
        while left:
            piece = src.read(min(left, 1 << 24))
            dst.write(piece)
            left -= len(piece)
    r = subprocess.run(["e2fsck", "-fn", part], capture_output=True, text=True)
    os.unlink(part)
    return r.returncode, r.stdout + r.stderr


def as_it_was(m):
    """What of the person's isn't as they left it."""
    wrong = []
    for path, text in {"/home/ana/letter.txt": "dear ben", "/etc/motd": "my own welcome", "/etc/oldconf": "mine too",
                       "/var/lib/software/toy/data": "an app"}.items():
        if (got := m.run("cat " + path)) != text:
            wrong.append((path, got))
    passwd = m.run("cat /etc/passwd") or ""
    if "ana:x:1000" not in passwd or "bob:x:1001" not in passwd:
        wrong.append(passwd)
    if "wheel:x:10:ana" not in (m.run("cat /etc/group") or ""):
        wrong.append("ana isn't an administrator any more")
    return wrong


NEXT = (882, 557)
fd, disk = tempfile.mkstemp(suffix=".img")
os.close(fd)
os.truncate(disk, 1024 * 1024 * 1024)
blank = os.path.join(tmp, "blank.img")
open(blank, "w").close()
os.truncate(blank, 512 * 1024 * 1024)
try:
    with Machine(extra_disks=[disk]) as m:
        m.run("install --yes --user ana --password secret --time-zone Europe/Paris /dev/vdb", timeout=600)
    with Machine(uefi_disk=disk, account=ANA) as m:
        m.run("echo dear ben > /home/ana/letter.txt")
        m.run("echo my own welcome > /etc/motd")
        m.run("useradd bob")
        m.run("mkdir -p /var/lib/software/toy; echo an app > /var/lib/software/toy/data")
        # Older: a program that isn't the new one, and two files that only the old system came
        # with, one of them changed since.
        m.run("echo an older program > /bin/eyes")
        m.run("echo old > /usr/share/leftover")
        m.run("echo mine too > /etc/oldconf")
        listed = "/var/lib/kite/files"
        m.run(f"echo f {zlib.crc32(b'old' + bytes([10])):08x} usr/share/leftover >> {listed}")
        m.run(f"echo f 00000000 etc/oldconf >> {listed}")
        check("(used, and made to look older)", not as_it_was(m), as_it_was(m))

    with Machine(extra_disks=[disk, blank]) as m:
        said = m.run("install --update /dev/vdc")
        check("a disk without Kite can't be updated", said is not None and "no Kite on that disk" in said, said)
        real = m.run("ls -l /bin/eyes")
        m.run("install 2>/tmp/err &")
        time.sleep(5)
        click(m, NEXT)
        click(m, (640, 200))  # the first disk in the list: vdb
        click(m, NEXT)
        screen(m, "offer")
        click(m, NEXT)  # Update Kite
        deadline = time.time() + 300
        while time.time() < deadline:
            time.sleep(3)
            rows = screen(m, "done")
            lit = [sum(1 for x in range(*span) if sum(rows[556][x][:3]) > 350) for span in ((800, 916), (700, 790))]
            if all(lit):  # Later, Restart Now
                break
        check("the window finds it and updates it", time.time() < deadline, m.run("cat /tmp/err"))
    code, said = fsck(disk)
    check("the file system is sound", code == 0, said)

    with Machine(uefi_disk=disk, account=ANA) as m:
        wrong = as_it_was(m)
        check("files, accounts, apps and changed settings are as they were", not wrong, wrong)
        here = m.run("ls -l /bin/eyes")
        check("the system's programs are the new ones", here is not None and here.split()[4:5] == real.split()[4:5], (here, real))
        gone = m.run("cat /usr/share/leftover")
        check("what only the old system came with is gone", gone is not None and "No such file" in gone, gone)
        who = m.run("ls -l /bin/users")
        check("set-user-id programs still are (she got in with sudo)", who is not None and who.startswith("-rws"), who)
        zone = m.run("cat /etc/timezone")
        check("the time zone too", zone == "Europe/Paris", zone)
        m.run("echo an older program > /bin/eyes")

    # The power goes in the middle of the next one.
    with Machine(extra_disks=[disk]) as m:
        m.type("install --update /dev/vdb\r")
        m._expect("Copying the system: 4", 120)  # 40-odd MiB in
    with Machine(uefi_disk=disk, account=ANA) as m:
        wrong = as_it_was(m)
        check("with the power gone halfway, it still starts, nothing lost", not wrong, wrong)
    with Machine(extra_disks=[disk]) as m:
        said = m.run("install --update /dev/vdb", timeout=300)
        check("doing it again works", said is not None and "is updated" in said, said)
    with Machine(uefi_disk=disk, account=ANA) as m:
        wrong = as_it_was(m)
        here = m.run("ls -l /bin/eyes")
        check("and finishes it", not wrong and here.split()[4:5] == real.split()[4:5], (wrong, here))
        left = m.run("ls /bin /etc /usr/lib /usr/share") or "nothing said"
        check("without half-written files left", ".kite-new" not in left, [l for l in left.split() if "kite-new" in l])
    code, said = fsck(disk)
    check("and the file system is sound", code == 0, said)
finally:
    os.unlink(disk)
    shutil.rmtree(tmp)

print(f"{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
