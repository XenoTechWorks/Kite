#!/usr/bin/env python3
"""Kite's own bootloader (boot/), under UEFI firmware:

- it starts the ISO as a CD and as a USB stick, with one processor and with several, with more
  memory than fits below 4 GiB, and the kernel finds everything it finds when Limine starts it;
- its menu: a key stops the countdown, Up and Down choose, "command line only" passes `text`;
- when a file is missing it says so, and a key goes back to the menu;
- Shut Down in the menu switches the machine off.

    python3 tests/bootloader.py      (OUT=dir saves screenshots there)
"""

import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time

from machine import ROOT, ovmf

results = []
tmp = tempfile.mkdtemp()
out = os.environ.get("OUT", tmp)
ISO = os.path.join(ROOT, "out/kite.iso")


def check(name, ok, detail=""):
    results.append(bool(ok))
    print(f"{'ok  ' if ok else 'FAIL'}  {name}" + ("" if ok else f"\n      {str(detail)[-900:]!r}"), flush=True)


class Boot:
    """One start of the machine, watched from outside."""

    def __init__(self, media, smp=2, memory="1G", firmware=True):
        self.log = os.path.join(tmp, "serial.txt")
        self.mon = os.path.join(tmp, "monitor")
        for path in (self.log, self.mon):
            if os.path.exists(path):
                os.unlink(path)
        self.qemu = subprocess.Popen(
            ["qemu-system-x86_64", "-M", "q35", "-m", memory, "-smp", str(smp), *(["-bios", ovmf()] if firmware else []), *media,
             "-serial", f"file:{self.log}", "-display", "none", "-no-reboot", "-monitor", f"unix:{self.mon},server,nowait"],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.qemu.kill()
        self.qemu.wait()

    def text(self):
        with open(self.log, "rb") as f:
            return re.sub(rb"\x1b\[[0-9;?=]*[A-Za-z]", b"", f.read()).decode(errors="replace").replace("\r", "")

    def wait(self, what, seconds=120):
        deadline = time.time() + seconds
        while time.time() < deadline:
            if os.path.exists(self.log) and what in self.text():
                return True
            if self.qemu.poll() is not None:
                return False
            time.sleep(0.1)
        return False

    def monitor(self, command):
        with socket.socket(socket.AF_UNIX) as s:
            s.connect(self.mon)
            time.sleep(0.1)
            s.sendall(command.encode() + b"\n")
            time.sleep(0.3)

    def key(self, *names):
        for name in names:
            self.monitor("sendkey " + name)

    def shot(self, name):
        path = os.path.join(out, name + ".png")
        self.monitor(f"screendump {path} -f png")
        return path


CD = ["-cdrom", ISO]
USB = ["-drive", f"file={ISO},if=none,id=u,format=raw,readonly=on", "-device", "qemu-xhci", "-device", "usb-storage,drive=u"]


def facts(text):
    """What the kernel says it found, apart from amounts and addresses."""
    return sorted(re.sub(r"\d+ MiB free of \d+", "n", l.strip()) for l in text.splitlines()
                  if re.match(r"\[ *(OK|WARN|FAILED) *\]", l.strip()))


try:
    with Boot(CD, firmware=False) as b:
        check("Limine still starts it without UEFI", b.wait("Started the login screen"), "no login screen")
        time.sleep(1)
        limine = facts(b.text())
    with Boot(CD) as b:
        check("from a CD", b.wait("Started the login screen"), b.text())
        time.sleep(1)
        check("by Kite's bootloader", "[boot] starting Kite" in b.text(), b.text())
        check("the kernel finds the same as with Limine", facts(b.text()) == limine, (set(facts(b.text())) ^ set(limine)))
    with Boot(USB) as b:
        check("from a USB stick", b.wait("Started the login screen"), b.text())
    with Boot(CD, smp=1) as b:
        check("with one processor", b.wait("1 of 1 processors up") and b.wait("Started the login screen"), b.text())
    with Boot(CD, smp=8, memory="6G") as b:
        check("with eight, and 6 GiB of memory", b.wait("8 of 8 processors up") and b.wait("CPUs: 8") and b.wait("Started the login screen"), b.text())
        free = re.search(r"Memory: (\d+) MiB free", b.text())
        check("all the memory is there to use", free and int(free[1]) > 5000, b.text())

    with Boot(CD) as b:
        b.wait("Kite's bootloader")
        time.sleep(1)
        b.key("down")
        time.sleep(4)
        check("a key stops the countdown", "[boot] starting" not in b.text(), b.text())
        b.shot("bootloader-menu")
        b.key("ret")
        check("the second entry starts the command line", b.wait("[boot] starting Kite (command line only)")
              and b.wait("Not starting the login screen"), b.text())

    with Boot(CD) as b:
        b.wait("Kite's bootloader")
        time.sleep(1)
        b.key("up", "ret")  # up from the first entry is the last: Shut Down
        for _ in range(50):
            if b.qemu.poll() is not None:
                break
            time.sleep(0.1)
        check("Shut Down switches the machine off", b.qemu.poll() is not None)

    esp = os.path.join(tmp, "esp")
    os.makedirs(os.path.join(esp, "EFI/BOOT"))
    os.makedirs(os.path.join(esp, "boot/limine"))
    shutil.copy(os.path.join(ROOT, "out/BOOTX64.EFI"), os.path.join(esp, "EFI/BOOT/BOOTX64.EFI"))
    shutil.copy(os.path.join(ROOT, "out/iso/boot/kernel"), os.path.join(esp, "boot/kernel"))
    shutil.copy(os.path.join(ROOT, "limine.conf"), os.path.join(esp, "boot/limine/limine.conf"))
    with Boot(["-drive", f"file=fat:rw:{esp},format=raw,if=none,id=e", "-device", "virtio-blk-pci,drive=e"]) as b:
        check("a missing file is named", b.wait("/boot/initramfs.cpio isn't there."), b.text())
        time.sleep(0.5)
        b.shot("bootloader-problem")
        b.key("spc")
        time.sleep(4)
        check("then a key leads back to the menu, which waits", b.text().count("[boot] starting") == 1, b.text())
        b.key("ret")
        time.sleep(1)
        check("to try again", b.text().count("[boot] starting Kite") == 2, b.text())
finally:
    shutil.rmtree(tmp)

print(f"{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
