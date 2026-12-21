"""Drives Kite in QEMU over its serial port: boot, type a command, wait for the shell's
prompt to come back, and hand back exactly what that command printed."""

import os
import re
import select
import shutil
import struct
import subprocess
import tempfile
import time
import zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ANSI = re.compile(rb"\x1b\[[0-9;?]*[A-Za-z]")
# Any user's prompt: "root:~# " or "jax:~$ ".
PROMPT = re.compile(rb"[A-Za-z0-9_.-]+:[^\r\n]*[#$] $")


def ovmf():
    """UEFI firmware for QEMU, where distributions put it (or $OVMF)."""
    places = [os.environ.get("OVMF", ""), "/usr/share/ovmf/OVMF.fd", "/usr/share/edk2/x64/OVMF.4m.fd",
              "/usr/share/edk2/ovmf/OVMF.stateless.fd"]
    for path in places:
        if path and os.path.isfile(path):
            return path
    raise FileNotFoundError("no UEFI firmware for QEMU: install ovmf or edk2-ovmf, or set OVMF")


class Machine:
    def __init__(self, disk=None, scratch_disk=True, forward=(), desktop=False, extra_disks=(), uefi_disk=None, smp=None,
                 software=False, uefi=False, monitor=None, account=None):
        """disk: a disk image to attach (default: a fresh home disk, made as build.sh makes
        out/disk.img, so what someone installed on theirs doesn't change what tests see). With
        scratch_disk, a copy is used, so tests don't change the real one. forward: (host port, guest port) pairs,
        so something on this machine can connect to a server inside the guest. desktop: boot
        to the login screen as a user would; otherwise the kernel command line gets `text` (through QEMU's
        fw_cfg) and the screen stays the console. extra_disks: more disk images (vdb, vdc...),
        used as they are. uefi_disk: boot this disk (an installed system) with UEFI firmware
        instead of the ISO; it's the only disk. smp: how many CPUs (default: KITE_SMP from the
        environment, else 2). software: serve out/software (software/build.py's packages) where
        the guest's Software looks for them, as run.sh does. uefi: start the ISO with UEFI firmware,
        so with Kite's bootloader instead of Limine. monitor: its size, (width, height); without,
        QEMU's usual 1280x800. account: (name, password) of an administrator to log in as on
        the console, which asks on an installed system; commands then run as root, through sudo."""
        self.output = b""
        self._scratch = None
        self._server = serve_software() if software else None
        if disk is None and uefi_disk is None:
            fd, self._scratch = tempfile.mkstemp(suffix=".img")
            os.close(fd)
            fresh_disk(self._scratch)
            disk = self._scratch
        elif disk and scratch_disk:
            fd, self._scratch = tempfile.mkstemp(suffix=".img")
            os.close(fd)
            shutil.copyfile(disk, self._scratch)
            disk = self._scratch
        # QEMU's monitor on a socket, for screenshots.
        self._monitor = os.path.join(tempfile.gettempdir(), f"kite-monitor-{os.getpid()}-{id(self)}")
        boot = ["-cdrom", os.path.join(ROOT, "out/kite.iso")]
        if uefi:
            boot += ["-bios", ovmf()]
        if uefi_disk:
            boot = ["-bios", ovmf()]
            disk = uefi_disk
        cpus = smp or int(os.environ.get("KITE_SMP", "2"))
        # KITE_KVM=1: with KVM, as run.sh (the processors really run at once); KITE_MEM: memory.
        accel = ["-accel", "kvm", "-cpu", "max"] if os.environ.get("KITE_KVM") == "1" else []
        args = ["qemu-system-x86_64", "-M", "q35", *accel, "-m", os.environ.get("KITE_MEM", "1G"), "-smp", str(cpus), *boot,
                "-serial", "stdio", "-display", "none", "-no-reboot",
                "-monitor", f"unix:{self._monitor},server,nowait",
                "-qmp", f"unix:{self._monitor}-qmp,server,nowait"]
        if monitor:
            args += ["-vga", "none", "-device", "VGA,xres=%d,yres=%d,vgamem_mb=64" % monitor]
        words = ([] if desktop else ["text"]) + ([f"software=http://10.0.2.2:{SOFTWARE_PORT}/"] if software else [])
        if words:
            args += ["-fw_cfg", "name=opt/kite/cmdline,string=" + " ".join(words)]
        if disk:
            args += ["-drive", f"file={disk},if=none,id=home,format=raw",
                     "-device", "virtio-blk-pci,drive=home,disable-legacy=on"]
        for i, extra in enumerate(extra_disks):
            args += ["-drive", f"file={extra},if=none,id=extra{i},format=raw",
                     "-device", f"virtio-blk-pci,drive=extra{i},disable-legacy=on"]
        # A sound card that plays to nowhere, so the driver and /dev/dsp are there to test.
        args += ["-audiodev", "none,id=snd0", "-device", "virtio-sound-pci,audiodev=snd0"]
        args += ["-device", "virtio-tablet-pci,disable-legacy=on",
                 "-netdev", "user,id=n0" + "".join(f",hostfwd=tcp:127.0.0.1:{h}-:{g}" for h, g in forward),
                 "-device", "virtio-net-pci,netdev=n0,disable-legacy=on"]
        self.qemu = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        if account:
            self._log_in_console(*account)
        else:
            self._wait_for_prompt(120 if uefi_disk else 60)

    def _expect(self, what, timeout, start=0):
        """Waits until `what` has been printed (after `start`). Where the output ends then."""
        deadline = time.time() + timeout
        while what.encode() not in self.output[start:]:
            if time.time() > deadline:
                raise RuntimeError(f"never saw {what!r}:\n" + self.text()[-2000:])
            self._read(0.2)
        return len(self.output)

    def _log_in_console(self, name, password):
        at = self._expect("login: ", 120)
        self.type(name + "\r")
        at = self._expect("Password: ", 20, at)
        self.type(password + "\r")
        if not self._wait_for_prompt(20, at):
            raise RuntimeError("couldn't log in:\n" + self.text()[-2000:])
        at = len(self.output)
        self.type("sudo fresh\r")
        at = self._expect(f"Password for {name}: ", 20, at)
        self.type(password + "\r")
        if not self._wait_for_prompt(20, at) or self.run("cd /root; whoami") != "root":
            raise RuntimeError("sudo didn't work:\n" + self.text()[-2000:])

    def _read(self, timeout):
        ready, _, _ = select.select([self.qemu.stdout], [], [], timeout)
        if not ready:
            return False
        chunk = os.read(self.qemu.stdout.fileno(), 65536)
        if not chunk:
            raise RuntimeError("QEMU exited:\n" + self.text())
        self.output += chunk
        return True

    def drain(self, quiet=0.3):
        """Reads what's been printed so far (until nothing comes for `quiet` seconds), so the next
        command's output doesn't include an earlier program's."""
        while self._read(quiet):
            pass

    def log_in(self, *keys):
        """At the login screen: types a password (key names; none for an account without one) for
        the account it offers, and waits for the desktop. True if it came."""
        deadline = time.time() + 60
        # (Usually pid 3, but services init starts first, like D-Bus's system bus, come before it.)
        look = "cat " + " ".join(f"/proc/{pid}/comm" for pid in range(2, 12)) + " 2>/dev/null"
        while "greeter" not in (self.run(look) or "") and time.time() < deadline:
            time.sleep(1)
        time.sleep(3)
        for key in (*keys, "ret"):
            self.monitor("sendkey " + key, wait=0.1)
        while time.time() < deadline:
            if "wayland-1" in (self.run("ls /run/user/0") or ""):
                time.sleep(5)  # the wallpaper and the panel
                return True
            time.sleep(1)
        return False

    def _wait_for_prompt(self, timeout, start=0):
        deadline = time.time() + timeout
        while time.time() < deadline:
            clean = ANSI.sub(b"", self.output[start:]).replace(b"\r", b"")
            if PROMPT.search(clean):
                return True
            self._read(0.2)
        return False

    def run(self, command, timeout=60):
        """Types `command` and returns its output (without the echoed command and the next prompt).
        None if the prompt didn't come back in time."""
        self.drain()
        start = len(self.output)
        self.qemu.stdin.write(command.encode() + b"\r")
        self.qemu.stdin.flush()
        # Wait for the echo of the command first, then for the prompt after its output.
        if not self._wait_for_prompt(timeout, start + len(command)):
            return None
        text = ANSI.sub(b"", self.output[start:]).replace(b"\r", b"").decode("utf-8", "replace")
        lines = text.split("\n")
        return "\n".join(lines[1:-1])  # drop the echoed command and the new prompt

    def text(self):
        return ANSI.sub(b"", self.output).replace(b"\r", b"").decode("utf-8", "replace")

    def monitor(self, command, wait=0.3):
        """Sends a command to QEMU's monitor."""
        import socket
        with socket.socket(socket.AF_UNIX) as s:
            s.connect(self._monitor)
            s.sendall(command.encode() + b"\n")
            time.sleep(wait)

    def screenshot(self, path):
        """Saves what's on the screen right now as a PNG."""
        self.monitor(f"screendump {os.path.abspath(path)} -f png", wait=1)

    def tablet(self, x, y, buttons=None, screen=(1280, 800)):
        """Puts the (virtio) tablet's pointer at screen pixel (x, y); then presses (1) or releases
        (0) the left button, if given. Uses QMP, which can send absolute pointer events."""
        import json
        import socket
        events = [{"type": "abs", "data": {"axis": "x", "value": x * 32768 // screen[0]}},
                  {"type": "abs", "data": {"axis": "y", "value": y * 32768 // screen[1]}}]
        if buttons is not None:
            events.append({"type": "btn", "data": {"down": bool(buttons), "button": "left"}})
        with socket.socket(socket.AF_UNIX) as s:
            s.connect(self._monitor + "-qmp")
            s.sendall(json.dumps({"execute": "qmp_capabilities"}).encode() + b"\n")
            s.sendall(json.dumps({"execute": "input-send-event", "arguments": {"events": events}}).encode() + b"\n")
            time.sleep(0.3)

    def mouse(self, dx=0, dy=0, buttons=None):
        """Moves the (PS/2) mouse by dx, dy pixels; then sets the buttons held, if given (1 left)."""
        # In steps like a real mouse's: QEMU may drop the rest of one big jump (a PS/2 packet
        # holds at most 127 pixels each way).
        while dx or dy:
            sx, sy = max(-100, min(100, dx)), max(-100, min(100, dy))
            self.monitor(f"mouse_move {sx} {sy}", wait=0.05)
            dx, dy = dx - sx, dy - sy
        time.sleep(0.25)
        if buttons is not None:
            self.monitor(f"mouse_button {buttons}")

    def type(self, text):
        """Sends keys without waiting for anything (for interactive programs)."""
        self.qemu.stdin.write(text.encode())
        self.qemu.stdin.flush()

    def close(self):
        if self.qemu.poll() is None:
            self.qemu.kill()
            self.qemu.wait()
        if self._server:
            self._server.shutdown()
            self._server.server_close()
        if self._scratch:
            os.unlink(self._scratch)
        for path in (self._monitor, self._monitor + "-qmp"):
            if os.path.exists(path):
                os.unlink(path)

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.close()


def fresh_disk(path):
    """Makes a home disk at `path` as build.sh makes out/disk.img for a first boot (4 GiB, sparse)."""
    subprocess.run(["mkfs.ext2", "-q", "-F", "-L", "home", "-d", os.path.join(ROOT, "disk"), path, "4096M"], check=True)


SOFTWARE_PORT = 8086  # the guest reaches it at 10.0.2.2 (QEMU's user network)


def serve_software():
    """Serves out/software over HTTP on this machine's loopback, in a background thread. None if
    something serves that port already (run.sh, for a Kite someone is using): that's used."""
    import functools
    import http.server
    import threading
    folder = os.path.join(ROOT, "out", "software")
    if not os.path.exists(os.path.join(folder, "index")):
        raise RuntimeError("no out/software/index: run software/build.py first")

    class Quiet(http.server.SimpleHTTPRequestHandler):
        def log_message(self, *args):
            pass

    try:
        server = http.server.ThreadingHTTPServer(("127.0.0.1", SOFTWARE_PORT), functools.partial(Quiet, directory=folder))
    except OSError:
        return None
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def read_png(path):
    """(width, height, rows of RGB tuples) from an 8-bit RGB/RGBA PNG like QEMU's screendump."""
    data = open(path, "rb").read()
    pos, idat, width, height, channels = 8, b"", 0, 0, 3
    while pos < len(data):
        length, kind = struct.unpack(">I4s", data[pos:pos + 8])
        body = data[pos + 8:pos + 8 + length]
        if kind == b"IHDR":
            width, height, _, color = struct.unpack(">IIBB", body[:10])
            channels = 4 if color == 6 else 3
        elif kind == b"IDAT":
            idat += body
        pos += 12 + length
    raw = zlib.decompress(idat)
    stride = width * channels
    rows, prev, i = [], bytearray(stride), 0
    for _ in range(height):
        kind, line = raw[i], bytearray(raw[i + 1:i + 1 + stride])
        i += 1 + stride
        for x in range(stride):
            a = line[x - channels] if x >= channels else 0
            b, c = prev[x], prev[x - channels] if x >= channels else 0
            if kind == 1:
                line[x] = (line[x] + a) & 255
            elif kind == 2:
                line[x] = (line[x] + b) & 255
            elif kind == 3:
                line[x] = (line[x] + (a + b) // 2) & 255
            elif kind == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[x] = (line[x] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        rows.append([tuple(line[x:x + 3]) for x in range(0, stride, channels)])
        prev = line
    return width, height, rows
