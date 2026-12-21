#!/usr/bin/env python3
"""D-Bus, dconf and libpeas (Software's "dbus", "dconf" and "libpeas" packages), in a session:

- init made /etc/machine-id;
- installing dbus starts the system bus at /run/dbus/system_bus_socket, which answers and runs as
  messagebus (not root); after a restart, init starts it;
- with dbus installed, logging in starts a session bus at /run/user/0/bus, and it answers;
- GSettings goes through dconf: a setting starts at the GTK package's default, changes, is kept
  in ~/.config/dconf/user (dconf-service, started by the bus), and reads back with `dconf`;
- peas-check loads a C plugin through libpeas 2;
- a GTK 4 app still opens with the bus there.

Needs out/software (software/build-in-container.sh).

    python3 tests/dbus.py
"""

import datetime
import os
import shutil
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(__file__))
from machine import ROOT, Machine  # noqa: E402

out = os.path.join(ROOT, "out", "screenshots", datetime.date.today().isoformat())
os.makedirs(out, exist_ok=True)
results = []


def check(what, ok, detail=None):
    results.append(bool(ok))
    print(("ok   " if ok else "FAIL ") + what + ("" if ok or detail is None else f"\n     {str(detail)[:1500]}"))


SYSTEM_BUS = ("dbus-send --system --print-reply --dest=org.freedesktop.DBus /org/freedesktop/DBus "
              "org.freedesktop.DBus.{} 2>&1")


def check_system_bus(m, when):
    """The system bus answers, and the daemon runs as messagebus (uid 101), not root."""
    names = m.run(SYSTEM_BUS.format("ListNames"), timeout=60)
    check(f"{when}, the system bus answers", names is not None and '"org.freedesktop.DBus"' in names, names)
    # (Asked about itself, the bus says whose its own process is.)
    who = m.run(SYSTEM_BUS.format("GetConnectionUnixUser string:org.freedesktop.DBus"), timeout=60)
    check(f"{when}, it runs as messagebus", who is not None and "uint32 101" in who, who)


# A disk of its own, so the second boot finds what the first installed.
fd, disk = tempfile.mkstemp(suffix=".img")
os.close(fd)
shutil.copyfile(os.path.join(ROOT, "out/disk.img"), disk)

with Machine(disk=disk, scratch_disk=False, desktop=True, software=True) as m:
    mid = m.run("cat /etc/machine-id")
    check("init made /etc/machine-id", mid is not None and len(mid.strip()) == 32, mid)

    # Installed before logging in, so Lumen finds dbus-daemon when it starts.
    got = m.run("pkg get gtk dbus dconf libpeas gtk4-demo", timeout=600)
    check("pkg get installs them", got is not None and got.count("Installed ") == 5, got)
    check_system_bus(m, "once dbus is installed")
    check("logging in starts Lumen", m.log_in())

    for var in ("WAYLAND_DISPLAY=wayland-1", "XDG_RUNTIME_DIR=/run/user/0", "GDK_BACKEND=wayland",
                "GSK_RENDERER=cairo", "NO_AT_BRIDGE=1", "GTK_A11Y=none",
                "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/0/bus"):
        m.run(f"export {var}")

    names = m.run("dbus-send --session --print-reply --dest=org.freedesktop.DBus /org/freedesktop/DBus "
                  "org.freedesktop.DBus.ListNames 2>&1", timeout=60)
    check("the session bus answers", names is not None and '"org.freedesktop.DBus"' in names, names)

    before = m.run("gsettings get org.gnome.desktop.interface font-name 2>&1", timeout=60)
    check("GSettings starts at GTK's default", before is not None and before.strip() == "'Inter 10'", before)
    m.run("gsettings set org.gnome.desktop.interface font-name 'Inter 12' 2>&1", timeout=60)
    time.sleep(2)
    after = m.run("gsettings get org.gnome.desktop.interface font-name 2>&1", timeout=60)
    check("gsettings set changes it", after is not None and after.strip() == "'Inter 12'", after)
    stored = m.run("dconf read /org/gnome/desktop/interface/font-name 2>&1", timeout=60)
    check("dconf has it", stored is not None and stored.strip() == "'Inter 12'", stored)
    kept = m.run("ls /root/.config/dconf 2>&1")
    check("it's kept in ~/.config/dconf/user", kept is not None and "user" in kept.split(), kept)
    names = m.run("dbus-send --session --print-reply --dest=org.freedesktop.DBus /org/freedesktop/DBus "
                  "org.freedesktop.DBus.ListNames 2>&1", timeout=60)
    check("the bus started dconf-service", names is not None and '"ca.desrt.dconf"' in names, names)

    peas = m.run("peas-check 2>&1", timeout=60)
    check("peas-check loads a plugin through libpeas 2",
          peas is not None and "hello from a plugin" in peas and "ok: the plugin loaded and ran" in peas, peas)

    m.run("gtk4-demo > /tmp/gtk4-demo.log 2>&1 &")
    time.sleep(40)
    m.screenshot(os.path.join(out, "dbus-gtk4-demo.png"))
    jobs = m.run("jobs")
    log = m.run("cat /tmp/gtk4-demo.log")
    check("a GTK 4 app still opens, with the bus", jobs is not None and "Running" in jobs and "gtk4-demo" in jobs,
          (jobs, log))

    unsupported = [l for l in m.text().splitlines() if "[kernel]" in l]
    print("kernel said:\n  " + "\n  ".join(unsupported[-20:]) if unsupported else "kernel said nothing")

# The same disk again: init starts the system bus as it boots.
try:
    with Machine(disk=disk, scratch_disk=False, software=True) as m:
        check("after a restart, init starts the system bus", "Started D-Bus's system bus" in m.text(),
              [l for l in m.text().splitlines() if "D-Bus" in l])
        check_system_bus(m, "after a restart")
finally:
    os.remove(disk)

print(f"{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
