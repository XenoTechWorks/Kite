#!/usr/bin/env python3
"""Boots Kite, runs each command after the previous one has finished, and checks that
its output contains the expected text. Prints ok/FAIL per check; exit status 1 if any failed.

    tests/smoke.py              all checks
    tests/smoke.py fastfetch    only checks whose command contains "fastfetch"
"""

import sys

from machine import Machine

# (command, text its output must contain)
CHECKS = [
    ("uname -a", "Linux kite"),
    ("ls /", "lib64"),
    ("hello-static one two", "argument 2: two"),
    ("hello-dynamic", "Hello from glibc"),
    ("echo piped | cat", "piped"),
    ("cat /etc/os-release > /tmp/x && cat /tmp/x", 'PRETTY_NAME="Kite'),
    ("cd /tmp; mkdir -p a/b; ls a", "b"),
    ("rm -r /tmp/a; ls /tmp", "x"),
    ("nosuchcommand; echo status $?", "status 127"),
    ("false || echo fallback", "fallback"),
    ("fresh -c 'echo $# $1 $0' name one two", "2 one name"),
    # "$@": each argument one word, even with a space in it.
    ("fresh -c 'hello-static \"$@\"' name 'a b' c", "argument 2: c"),
    ("kill 99999", "No such process"),
    ("printf 'x\\ny\\nz\\n' > /tmp/l; head -n 1 /tmp/l; tail -n 1 /tmp/l", "x\nz"),
    ("printf '%s=%03d|%-4s|%x\\n' n 7 ab 255", "n=007|ab  |ff"),
    ("kill -NOPE 1", "no such signal"),
    ("cat /proc/meminfo", "MemTotal:"),
    ("ls /proc/self/", "cmdline"),
    ("fastfetch", "Kernel: Linux 6.12.0-kite"),
    ("glance", "Kernel"),
    ("signal-test", "signals: 11/11 passed"),
    ("thread-test", "threads: 6/6 passed"),
    ("events-test", "events: 43/43 passed"),
    ("pty-test", "ptys: 15/15 passed"),
    ("jail-test", "jail: 5/5 passed"),
    ("sandbox-test", "sandbox: 16/16 passed"),
    ("memfd-test", "memfd: 12/12 passed"),
    ("edges-test /tmp", "edges: 30/30 passed"),   # the in-memory file system
    ("edges-test /root", "edges: 30/30 passed"),  # ext2 on the disk
    ("anonmem-test", "anonmem: 11/11 passed"),
    ("cow-test", "cow: 8/8 passed"),
    ("trace-test", "trace: 10/10 passed"),
    ("strace -o /tmp/strace.txt echo traced > /dev/null; cat /tmp/strace.txt", 'write(1, "traced\\n", 7) '),
    ("hello.exe one", "Hello from Windows! 2 argument(s)"),
    ("winapi.exe", "winapi: 9/9 passed"),
    ("winapi.exe > /dev/null; echo windows exit $?", "windows exit 0"),
    ("files.exe", "files: 16/16 passed"),
    ("threads.exe", "winthreads: 9/9 passed"),
    ("hello-ucrt.exe", "Hello from Windows!"),
    ("winapi-ucrt.exe", "winapi: 9/9 passed"),
    ("files-ucrt.exe", "files: 16/16 passed"),
    ("threads-ucrt.exe", "winthreads: 9/9 passed"),
    ("dlltest.exe", "dlls: 10/10 passed"),
    ("cpp.exe", "cpp: 7/7 passed"),
    ("cpp-dll.exe", "cpp: 7/7 passed"),
    ("busybox64.exe uname -a", "Windows_NT kite 10.0 19045"),
    ("busybox64.exe sh -c 'echo b a c | tr \" \" \"\\n\" | sort | tr -d \"\\n\"; echo'", "abc"),
    ("busybox64.exe sh -c 'x=$(echo sub); echo got $x'", "got sub"),
    ("busybox64.exe md5sum /etc/os-release | busybox64.exe cut -c1-8", ""),
    ("mkdir /root/r && cd /root/r && git init -q && echo hi > f && git add f && git commit -qm one && git log --oneline", "one"),
]


def main():
    only = sys.argv[1] if len(sys.argv) > 1 else None
    checks = [c for c in CHECKS if only is None or only in c[0]]
    failed = 0
    with Machine() as m:
        for command, expect in checks:
            out = m.run(command)
            if out is not None and expect in out and "kernel panic" not in out:
                print(f"\033[32mok\033[0m    {command}")
            else:
                failed += 1
                why = "no prompt came back (hung or crashed)" if out is None else f'expected "{expect}"'
                print(f"\033[31mFAIL\033[0m  {command} ({why})")
                print("      " + (out or m.text()[-2000:]).replace("\n", "\n      "))
    print(f"{len(checks) - failed}/{len(checks)} passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
