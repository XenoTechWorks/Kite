#!/usr/bin/env python3
"""The installer: puts Kite on a blank second disk, then boots that disk on its own
with UEFI firmware (no ISO).

- `install --list` sees both disks, and won't offer the one /root is on;
- `install --yes /dev/vdb` writes a GPT with an EFI system partition and a system partition;
- checked from outside: sgdisk reads the table, e2fsck finds the system's ext2 clean and every
  file of the boot archive in it, mtools reads the FAT32 boot partition and its kernel is the
  ISO's, byte for byte (and there's no boot archive on it: the system is on the disk);
- booted with OVMF from that disk alone, / is the system partition (/dev, /proc, /tmp still in
  memory); the account made by the installer (`--user ana --password ...`) is there, with its
  home and its password, and the time zone (`--time-zone Europe/Paris`) is /etc/localtime and
  what `ls` shows times in; and a change to /etc, a file in /root and a new account with its
  home in /home are still there after a reboot, with no copies of the accounts kept under /root.

    python3 tests/install.py
"""

import os
import datetime
import re
import stat
import subprocess
import sys
import tempfile
import time
import zoneinfo

from machine import ROOT, Machine, read_png

results = []


def typed(m, keys, wait=1.0):
    m.type(keys)
    time.sleep(wait)
    m.drain(0.3)


def answer(m, command, *exchange):
    """Types a command, then answers its prompts (prompt, reply), and waits for a shell prompt."""
    start = len(m.output)
    m.type(command)
    for prompt, reply in exchange:
        deadline = time.time() + 20
        while prompt.encode() not in m.output[start:] and time.time() < deadline:
            m.drain(0.2)
        start = len(m.output)
        m.type(reply)
    m._wait_for_prompt(30, start)


def listed_entry(m, folder, name):
    """The `ls -l` line for `name` in `folder` (our ls has no -d), or what ls said."""
    out = m.run(f"ls -l {folder}") or ""
    return next((line for line in out.splitlines() if line.split()[-1:] == [name] or f" {name} -> " in line), out)


def check(name, ok, detail=""):
    results.append(ok)
    print(f"{'ok  ' if ok else 'FAIL'}  {name}" + ("" if ok else f"\n      {detail!r}"))


fd, target = tempfile.mkstemp(suffix=".img")
os.close(fd)
os.truncate(target, 1024 * 1024 * 1024)
tmp = tempfile.mkdtemp()
try:
    with Machine(extra_disks=[target]) as m:
        listed = m.run("install --list")
        check("install --list shows both disks, /root's as not usable", listed is not None and "/dev/vdb  1024 MiB" in listed
              and "/dev/vda" in listed and "can't install here" in listed, listed)
        refused = m.run("install --yes /dev/vda")
        check("it won't install over the disk /root is on", refused is not None and "this system is using" in refused, refused)
        # Without arguments it's a window (here over the console, as from Lumen's Apps menu).
        before = os.path.join(tmp, "before.png")
        m.screenshot(before)
        m.run("install &")
        time.sleep(5)
        shot = os.path.join(os.environ.get("OUT", tmp), "install-window.png")
        m.screenshot(shot)
        _, _, rows_before = read_png(before)
        _, _, rows = read_png(shot)
        check("without arguments it opens a window", rows[400][640] != rows_before[400][640])
        m.run("kill %1")
        bad = m.run("install --yes --user Ana --password x /dev/vdb")
        check("it won't make an account with a name Linux wouldn't take", bad is not None and "lowercase" in bad, bad)
        bad = m.run("install --yes --time-zone Mars/Olympus /dev/vdb")
        check("nor set a time zone there isn't", bad is not None and "no time zone" in bad, bad)
        done = m.run('install --yes --user ana --full-name "Ana Lima" --password secret --time-zone Europe/Paris /dev/vdb',
                     timeout=900)
        check("install --yes /dev/vdb finishes", done is not None and "is installed on /dev/vdb" in done, done)

    # From outside: the partition table, the system's file system, the boot partition.
    table = subprocess.run(["sgdisk", "-p", target], capture_output=True, text=True).stdout
    parts = re.findall(r"^\s+(\d+)\s+(\d+)\s+(\d+)\s+.*?\s+(EF00|8300)\s+(.*)$", table, re.M)
    check("sgdisk reads a GPT with the EFI system partition and the system", [p[3] for p in parts] == ["EF00", "8300"]
          and parts[1][4].strip() == "Kite system", table)
    verify = subprocess.run(["sgdisk", "-v", target], capture_output=True, text=True).stdout
    check("sgdisk finds no problems", "No problems found" in verify, verify)
    if len(parts) == 2:
        esp_first, home_first, home_last = int(parts[0][1]), int(parts[1][1]), int(parts[1][2])
        home = os.path.join(tmp, "system.img")
        with open(target, "rb") as src, open(home, "wb") as dst:
            src.seek(home_first * 512)
            left = (home_last - home_first + 1) * 512
            while left:
                chunk = src.read(min(left, 1 << 24))
                dst.write(chunk)
                left -= len(chunk)
        fsck = subprocess.run(["e2fsck", "-fn", home], capture_output=True, text=True)
        check("e2fsck finds the system's file system clean", fsck.returncode == 0, fsck.stdout + fsck.stderr)
        # Every entry of the boot archive, with its kind, permissions and size (or link target).
        archive = subprocess.run(["cpio", "-itv", "--quiet", "-F", os.path.join(ROOT, "out/initramfs.cpio")],
                                 capture_output=True, text=True).stdout
        wanted = {}
        for line in archive.splitlines():
            f = line.split()
            name = "/" + f[8].removeprefix("./").lstrip("/") if len(f) > 8 else ""
            if name in ("", "/"):
                continue
            wanted[name] = (f[0], None if f[0][0] != "-" else int(f[4]), f[10] if f[0][0] == "l" else None)
        os.makedirs(tmp + "/tree")
        subprocess.run(["debugfs", "-R", "rdump / " + tmp + "/tree", home], capture_output=True, text=True)
        # (rdump, not being root, drops set-user-id: the permissions come from debugfs's listings.)
        folders = ["/"] + [n for n, (perm, _, _) in wanted.items() if perm[0] == "d"]
        commands = os.path.join(tmp, "commands")
        with open(commands, "w") as f:
            f.write("".join(f"ls -p {d}\n" for d in folders))
        listings = subprocess.run(["debugfs", "-f", commands, home], capture_output=True, text=True).stdout
        modes, folder = {}, "/"
        for line in listings.splitlines():
            if line.startswith("debugfs: ls -p "):
                folder = line[len("debugfs: ls -p "):]
            elif line.startswith("/"):
                _, _, mode, _, _, entry, *_ = line.split("/")
                if entry not in (".", ".."):
                    modes[(folder.rstrip("/") + "/" + entry)] = int(mode, 8)
        missing, wrong = [], []
        for name, (perm, size, link_to) in wanted.items():
            here = tmp + "/tree" + name
            if not os.path.lexists(here):
                missing.append(name)
                continue
            st = os.lstat(here)
            mode = modes.get(name)
            if perm[0] != "l" and (mode is None or stat.filemode(mode) != perm):
                wrong.append((name, perm, mode and stat.filemode(mode)))
            # (The account files grow by the account the installer adds.)
            grown = name in ("/etc/passwd", "/etc/group", "/etc/shadow") and st.st_size > size
            if perm[0] == "-" and st.st_size != size and not grown:
                wrong.append((name, size, st.st_size))
            if perm[0] == "l" and os.readlink(here) != link_to:
                wrong.append((name, link_to, os.readlink(here)))
        check(f"every one of the boot archive's {len(wanted)} entries is on it", not missing, missing[:10])
        check("with the same permissions (set-user-id too), sizes and link targets", not wrong, wrong[:10])
        subprocess.run(["rm", "-rf", tmp + "/tree"])
        image = f"{target}@@{esp_first * 512}"
        listing = subprocess.run(["mdir", "-i", image, "::/boot"], capture_output=True, text=True,
                                 env={**os.environ, "MTOOLS_SKIP_CHECK": "1"}).stdout
        check("the boot partition has the kernel and no boot archive", "kernel" in listing and "initramfs" not in listing, listing)
        copied = os.path.join(tmp, "kernel")
        subprocess.run(["mcopy", "-i", image, "::/boot/kernel", copied], env={**os.environ, "MTOOLS_SKIP_CHECK": "1"})
        same = os.path.exists(copied) and open(copied, "rb").read() == open(os.path.join(ROOT, "out/iso/boot/kernel"), "rb").read()
        check("its kernel is the ISO's, byte for byte", same)

    # Boot it: UEFI firmware, the installed disk alone.
    with Machine(uefi_disk=target, account=("ana", "secret")) as m:
        log = m.text()
        check("Kite's bootloader starts it", "[boot] starting Kite" in log, log[:600])
        check("it boots from the disk with UEFI", "Started /sbin/init (pid 1)" in log, log[-2000:])
        check("/ is the system partition", "Mounted / (ext2 on /dev/vda2)" in log and "Unpacked the root" not in log, log[-2000:])
        mounts = m.run("cat /proc/mounts")
        check("/proc/mounts: / on the disk; /dev, /tmp, /run in memory", mounts is not None
              and "/dev/vda2 / ext2" in mounts and "devtmpfs /dev devtmpfs" in mounts and "tmpfs /tmp tmpfs" in mounts
              and "tmpfs /run tmpfs" in mounts, mounts)
        listing = m.run("ls /")
        check("ls / shows the system's folders", listing is not None and all(d in listing.split() for d in
              ["bin", "dev", "etc", "proc", "root", "sys", "tmp", "usr"]), listing)
        m.run("echo kept > /root/note.txt")
        m.run("echo changed > /etc/kite-test")
        m.run("echo gone > /tmp/scratch")
        passwd = m.run("cat /etc/passwd")
        check("the installer made the first account", passwd is not None
              and "ana:x:1000:1000:Ana Lima:/home/ana:/bin/fresh" in passwd, passwd)
        home = listed_entry(m, "/", "home"), listed_entry(m, "/home", "ana")
        check("/home is a folder of its own (not a link into /root), with ana's in it, hers alone",
              home[0].startswith("d") and home[1].startswith("drwx------") and " ana " in home[1], home)
        typed(m, "su ana\r", wait=1.5)
        answer(m, "su ana\r", ("Password: ", "secret\r"))
        who = m.run("whoami")
        check("the password chosen at install lets her in", who == "ana", who)
        shadow = m.run("cat /etc/shadow")
        check("she can't do root's things just like that", shadow is not None and "denied" in shadow, shadow)
        typed(m, "su\r", wait=1.5)
        who = m.run("whoami")
        check("su doesn't make her root: root is locked", who == "ana", who)
        answer(m, "sudo whoami\r", ("Password for ana: ", "secret\r"))
        check("sudo does, with her password", "\nroot\n" in m.text()[-120:], m.text()[-200:])
        wrong = m.run("echo wrong | sudo -S whoami")
        check("and not with another", wrong == "sudo: wrong password", wrong)
        m.run("exit")
        m.run("exit")
        zone = listed_entry(m, "/etc", "localtime")
        check("/etc/localtime points to the time zone chosen", "-> /usr/share/zoneinfo/Europe/Paris" in zone, zone)
        # ls -l shows a new file's time on the wall in Paris, not UTC.
        m.run("echo now > /root/clock-test")
        shown = listed_entry(m, "/root", "clock-test")
        paris = datetime.datetime.now(zoneinfo.ZoneInfo("Europe/Paris"))
        near = {(paris + datetime.timedelta(minutes=k)).strftime("%H:%M") for k in (-2, -1, 0, 1)}
        check("ls shows times in the time zone chosen", any(t in shown for t in near), (shown, sorted(near)))
        made = m.run("useradd bob")
        check("useradd makes another account", made is not None and "uid 1001" in made, made)
        typed(m, "su bob\r", wait=1.5)
        refused = m.run("sudo whoami")
        check("who isn't an administrator", refused is not None and "isn't an administrator" in refused, refused)
        m.run("exit")
        kept = m.run("ls -a /root")
        check("no copies of the accounts under /root", kept is not None and ".accounts" not in kept, kept)
        store = listed_entry(m, "/var/lib", "software")
        check("Software's store is a folder on the disk", store.startswith("d"), store)
    with Machine(uefi_disk=target, account=("ana", "secret")) as m:
        note = m.run("cat /root/note.txt")
        check("what's saved in /root is still there after a reboot", note is not None and note.strip() == "kept", note)
        etc = m.run("cat /etc/kite-test")
        check("a change in /etc is still there after a reboot", etc is not None and etc.strip() == "changed", etc)
        passwd = m.run("cat /etc/passwd")
        check("the accounts are still there after a reboot", passwd is not None and "ana:x:1000:1000" in passwd
              and "bob:x:1001:1001" in passwd, passwd)
        home = listed_entry(m, "/home", "bob")
        check("and so are their homes", home.startswith("d"), home)
        scratch = m.run("cat /tmp/scratch")
        check("/tmp starts empty (it's in memory)", scratch is not None and "No such file" in scratch, scratch)
finally:
    os.unlink(target)
    subprocess.run(["rm", "-rf", tmp])

print(f"{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
