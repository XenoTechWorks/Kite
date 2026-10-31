#!/usr/bin/env python3
"""The system at its limits (tests/stress.c, the same checks as on Linux):

- the disk filled to the last block: ENOSPC, nothing lost, room again after deleting, and the
  file system still consistent (e2fsck, afterwards, on this machine);
- a thousand files in one directory, renamed, read back and removed;
- memory allocated until it's refused, and given back;
- hundreds of processes at once;
- 256 MiB through a pipe.

The home disk here is a small empty one (64 MiB), so filling it doesn't take long.

    python3 tests/stress.py
"""

import os
import subprocess
import sys
import tempfile

from machine import Machine

results = []


def check(name, ok, detail=""):
    results.append(ok)
    print(f"{'ok  ' if ok else 'FAIL'}  {name}" + ("" if ok else f"\n      {detail!r}"))


fd, disk = tempfile.mkstemp(suffix=".img")
os.close(fd)
subprocess.run(["mkfs.ext2", "-q", "-F", "-L", "home", disk, "64M"], check=True)
try:
    with Machine(disk=disk, scratch_disk=False) as m:
        for mode, timeout in (("disk /root", 900), ("files /root/many 1000", 600),
                              ("memory", 600), ("procs 300", 300), ("pipe 256", 600)):
            out = m.run(f"stress-test {mode}", timeout=timeout)
            name = mode.split()[0]
            check(f"stress-test {mode}", out is not None and f"stress {name}:" in out and "FAIL" not in out, out)
        # Still working afterwards.
        out = m.run("echo still here; ls /root")
        check("the system still works afterwards", out is not None and "still here" in out, out)
    r = subprocess.run(["e2fsck", "-fn", disk], capture_output=True, text=True)
    check("e2fsck finds the disk consistent afterwards", r.returncode == 0, r.stdout[-1500:])
finally:
    os.unlink(disk)

print(f"{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
