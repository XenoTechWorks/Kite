#!/usr/bin/env python3
"""Flatpak (Software's "flatpak" package), end to end, without the network:

- bubblewrap, Flatpak's sandbox, makes one as an ordinary user, with every namespace;
- Flatpak commits a tiny runtime and an app to a local repository, installs both from it, and runs
  the app (sandbox-test, which is static, so the runtime can be empty);
- inside, the app sees its own files and /proc, and not the system's programs or the user's files;
  no new privileges and a seccomp filter are on, as Flatpak sets them.

Needs out/software (software/build-in-container.sh).

    python3 tests/flatpak.py
"""

import os
import sys

sys.path.insert(0, os.path.dirname(__file__))
from machine import Machine  # noqa: E402

results = []


def check(what, ok, detail=None):
    results.append(bool(ok))
    print(("ok   " if ok else "FAIL ") + what + ("" if ok or detail is None else f"\n     {str(detail)[:1500]}"))


def ran(output):
    """Whether a command run as `...; echo status $?` succeeded."""
    return output is not None and output.rstrip().endswith("status 0")


BIND = "--ro-bind /usr /usr --ro-bind /bin /bin --ro-bind /lib /lib --ro-bind /lib64 /lib64 --proc /proc --dev /dev --tmpfs /tmp"

with Machine(software=True) as m:
    got = m.run("pkg get flatpak", timeout=900)
    check("pkg get installs Flatpak", got is not None and "Installed flatpak." in got, got)

    out = m.run(f"sandbox-test --as-nobody bwrap --unshare-all {BIND} /bin/sh -c 'echo inside; ls /'; echo status $?", timeout=120)
    check("bubblewrap makes a sandbox for an ordinary user, with every namespace", ran(out) and "inside" in out, out)
    check("in it, only what it was given is there", out is not None and "usr" in out and "root" not in out and "etc" not in out, out)

    steps = [
        ("mkdir -p /tmp/fp/rt/usr/bin /tmp/fp/rt/files /tmp/fp/app", None),
        ("printf '[Runtime]\\nname=org.kite.Empty\\nruntime=org.kite.Empty/x86_64/1\\nsdk=org.kite.Empty/x86_64/1\\n' > /tmp/fp/rt/metadata", None),
        ("flatpak build-export --runtime /tmp/fp/repo /tmp/fp/rt 1; echo status $?", "a runtime can be committed to a repository"),
        ("flatpak --user remote-add --no-gpg-verify local /tmp/fp/repo; echo status $?", "the repository can be added as a remote"),
        ("flatpak --user install -y --noninteractive local org.kite.Empty//1; echo status $?", "the runtime installs from it"),
        ("flatpak build-init /tmp/fp/app org.kite.Probe org.kite.Empty org.kite.Empty 1; echo status $?", "an app can be built on it"),
        ("mkdir -p /tmp/fp/app/files/bin; cp /bin/sandbox-test /tmp/fp/app/files/bin/probe; echo status $?", None),
        ("flatpak build-finish --command=probe /tmp/fp/app; echo status $?", None),
        ("flatpak build-export /tmp/fp/repo /tmp/fp/app; echo status $?", None),
        ("flatpak --user install -y --noninteractive local org.kite.Probe; echo status $?", "the app installs, and its install scripts run"),
    ]
    for command, what in steps:
        out = m.run(command, timeout=300)
        if what:
            check(what, ran(out) and "not found" not in out, out)

    listed = m.run("flatpak list --columns=application")
    check("flatpak list shows both", listed is not None and "org.kite.Probe" in listed and "org.kite.Empty" in listed, listed)

    # (The serial console's shell has no session bus; Lumen gives apps one.)
    out = m.run("dbus-run-session -- flatpak run org.kite.Probe --probe one two; echo status $?", timeout=300)
    check("flatpak run runs the app, with its arguments", ran(out) and "probe: args one two" in out, out)
    check("it sees its own files and /proc", out is not None and "its own files at /app" in out and "/proc mounted" in out, out)
    check("and not the system's programs or the user's files",
          out is not None and "system's programs hidden" in out and "user's files hidden" in out, out)
    check("no new privileges and a seccomp filter are on", out is not None and "no new privileges on" in out and "seccomp filtering" in out, out)

    faults = [l for l in m.text().splitlines() if "[kernel]" in l and ("syscall" in l or "fault" in l)]
    check("the kernel has everything Flatpak asks for", not faults, "\n".join(faults))

print(f"{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
