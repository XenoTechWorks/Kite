#!/usr/bin/env python3
"""The power going while files are written: the next start mends the file system.

- tests/churn.c writes, renames and deletes without end and the machine is ended at a random
  moment, several times over; after the next start Linux's e2fsck finds nothing wrong, files from
  before are untouched, and the file being saved over and over is there, whole;
- damage done on purpose (debugfs: wrong counts, records, names for nothing) is mended as well;
- switching off properly leaves the disk marked clean, and the next start doesn't check it.

    python3 tests/powercut.py [SEED]
"""

import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import time

from machine import ROOT, Machine

results = []
tmp = tempfile.mkdtemp()
seed = int(sys.argv[1]) if len(sys.argv) > 1 else random.randrange(10000)
random.seed(seed)
print(f"(seed {seed})")


def check(name, ok, detail=""):
    results.append(bool(ok))
    print(f"{'ok  ' if ok else 'FAIL'}  {name}" + ("" if ok else f"\n      {str(detail)[:1500]!r}"), flush=True)


def debugfs(disk, *commands):
    for c in commands:
        subprocess.run(["debugfs", "-w", "-R", c, disk], capture_output=True)


def new_disk(*options):
    disk = os.path.join(tmp, "disk.img")
    if os.path.exists(disk):
        os.unlink(disk)
    with open(disk, "w") as f:
        f.truncate(256 << 20)
    subprocess.run(["mkfs.ext2", "-q", "-F", *options, disk], check=True)
    debugfs(disk, f"write {tmp}/churn churn", "sif churn mode 0100755", f"write {ROOT}/README.md before.txt")
    return disk


def fsck(disk):
    r = subprocess.run(["e2fsck", "-fn", disk], capture_output=True, text=True)
    return r.returncode, r.stdout


def said(m):
    found = re.search(r"ext2: not unmounted.*", m.text())
    return found.group(0) if found else ""


subprocess.run(["gcc", "-O1", "-static", "-o", tmp + "/churn", os.path.join(ROOT, "tests/churn.c")], check=True)
before = open(os.path.join(ROOT, "README.md")).read().strip()
try:
    broken = 0
    for k in range(8):
        disk = new_disk("-b", "4096" if k % 2 else "1024")
        with Machine(disk=disk, scratch_disk=False) as m:
            m.type("/root/churn\r")
            m._expect("round 5", 60)
            time.sleep(random.random() * 3)
        cut = fsck(disk)
        broken += cut[0] != 0
        with Machine(disk=disk, scratch_disk=False) as m:
            log = said(m)
            saved = m.run("cat /root/saved")
            old = m.run("cat /root/before.txt")
            again = m.run("echo more > /root/after; cat /root/after")
        code, told = fsck(disk)
        check(f"cut {k + 1}: mended ({'was damaged' if cut[0] else 'was sound'}; {log.removeprefix('ext2: not unmounted last time')[2:]})",
              code == 0 and log and "failed" not in log, (cut[1][-700:], log, told[-700:]))
        check("        nothing lost", re.fullmatch(r"version \d+, whole", saved or "") and (old or "").strip() == before and again == "more",
              (saved, again, (old or "")[:80]))
    print(f"({broken} of 8 cuts had left damage)")

    disk = new_disk()
    debugfs(disk, "mkdir folder", "write /etc/hostname folder/one", "write /etc/hostname two", "write /etc/hostname three", "ln two second-name",
            "sif two links_count 7", "sif folder links_count 9", "sif churn blocks 4", "clri three",
            "freeb 3000 900", "setb 200000 50", "ssv free_blocks_count 12", "ssv free_inodes_count 3", "ssv state 0")
    code, told = fsck(disk)
    check("(damaged on purpose)", code != 0)
    with Machine(disk=disk, scratch_disk=False) as m:
        log = said(m)
        listing = m.run("ls /root")
        m.type("poweroff\r")
        try:
            m.qemu.wait(20)
        except subprocess.TimeoutExpired:
            pass
        check("(poweroff ends it)", m.qemu.poll() is not None)
    code, told = fsck(disk)
    check("damage done on purpose is mended", code == 0 and "mended: " in log, (log, told))
    check("with the files there, and no name for nothing", listing and "two" in listing and "second-name" in listing and "three" not in listing, listing)
    state = subprocess.run(["dumpe2fs", "-h", disk], capture_output=True, text=True).stdout
    check("switched off properly, the disk is marked clean", re.search(r"Filesystem state:\s+clean", state), state[:600])
    with Machine(disk=disk, scratch_disk=False) as m:
        check("and isn't checked at the next start", said(m) == "", said(m))
finally:
    shutil.rmtree(tmp)

print(f"{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
