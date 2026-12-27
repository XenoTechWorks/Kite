# Kite in detail

How each part of Kite works, what it can do, and how it's tested. For what Kite is and how to start
it, see the [README](../README.md).

## What works today

- Boots on a 64-bit PC: with its own bootloader under UEFI, with Limine without (tested in QEMU).
- A login screen, a desktop that runs as whoever logged in, and locking, logging out, restarting and
  switching off from its menu.
- Processes and threads: `fork`, `clone` (threads share memory, files and signal handlers, as on
  Linux), `execve`, `wait4`, `exit`/`exit_group`, futexes, and a scheduler with time slices.
- Signals the Linux way: handlers run on Linux's `rt_sigframe` and return through `rt_sigreturn`,
  with masks, pending signals, `SA_RESTART`, `SIGCHLD`, and faults (`SIGSEGV` ...) a program can catch.
- Memory: each program gets its own address space, plus `brk`, `mmap`, `munmap`, `mprotect` and a
  stack that grows on demand. `fork` shares a program's pages with the child until one of them
  writes (copy-on-write).
- Programs: static Linux binaries, static-PIE, and **dynamically linked** ones through their own
  `ld-linux-x86-64.so.2` and `libc.so.6`. `#!` scripts too.
- Files: a VFS layer like Linux's, with an in-memory file system (like tmpfs) filled from a
  Linux-style initramfs (`cpio`; files made later, in `/tmp` say, are kept in memory pages
  rather than the kernel's heap, so they can be big, and mapping one shared shares its pages),
  **ext2 on a virtio disk** (read and write: the whole of `/` on an
  installed system, `/root` when the ISO finds a disk, so your files survive reboots), `mount` and
  `umount`, `/dev/null`, `/dev/zero`, `/dev/urandom`, `/dev/tty` and pipes.
  The disk is made by the real `mkfs.ext2`, and Linux's `e2fsck` checks it stays consistent. A disk
  that wasn't unmounted (the power went) is checked and mended when it's mounted next
  (`Inner::mend` in `kernel/src/fs/ext2.rs`): the free-space records and link counts are made to
  agree with the files, and half-made files without a name go.
- Terminals: Linux's line discipline (editing, echo, Ctrl+C/D/U/W, raw mode via `termios`) on the
  screen and on the serial port, and pseudo-terminals for programs that run others (see The
  command line). The screen understands the usual escape codes, 16 colors and line drawing.
- What event loops and servers are built on: `epoll` (level- and edge-triggered, one-shot),
  `eventfd`, `signalfd`, `timerfd`, `pidfd` (with `waitid`), Unix sockets (see Networking), timers
  that really go off (`alarm`, `setitimer`, and the timeouts of `poll`, `ppoll` and `epoll_wait`,
  which also take a signal mask to wait with), `sigwaitinfo`, `flock`, and `inotify` (watching
  files and folders: made, changed, closed, renamed, removed).
  Signals carry who sent them and why (a child's exit status for `SIGCHLD`). Python's `asyncio`
  runs on them.
- `ptrace`, so one program can watch and steer another: Ubuntu's own `strace` runs (`strace -f`
  follows a whole pipeline), stopping at each system call, signal, exec and fork; and Ubuntu's
  `gdb`, with breakpoints, single steps, backtraces and attaching to running programs (it has
  Python inside, so it's in the image only with `WITH_GDB=1 ./build.sh`).
- About 150 Linux system calls (see `kernel/src/sys/mod.rs`). Missing ones return `ENOSYS` and are
  logged once on the serial port, which shows what a new program needs next.

- `/proc` (meminfo, cpuinfo, uptime, stat, mounts, and each process's stat, status, cmdline, exe, fd)
  and the parts of `/sys` programs read today, including the machine's real identity from SMBIOS.
- The picture is the monitor's own size: the bootloader asks the firmware what the monitor says about
  itself (its EDID) and picks that mode, or the largest that fits. On a 4K monitor everything is drawn
  twice as large. To choose yourself, in `limine.conf`: `resolution: 1920x1080` in an entry, and
  `scale=1` (or 2, 3...) on its `cmdline`. `MONITOR=2560x1440 ./run.sh --uefi` tries one in QEMU, and
  `tests/screens.py` seven. The size is set at startup; there's one screen, and Limine (on computers
  without UEFI) may settle for a smaller mode on large monitors.
- The text console uses the Spleen 8x16 font with UTF-8, 160x50 characters at 1280x800.

The proof: `hello-static` and `hello-dynamic` are ordinary C programs built by gcc against glibc and
copied in unchanged, and they run. So do **fastfetch** (built from its own unchanged source) and
**git** (Ubuntu's own `/usr/bin/git`): init, add, commit, branches, merges, diff, stash, log --graph.
`signal-test`, `thread-test`, `events-test` and `trace-test` check signals (and job control),
glibc pthreads, epoll, eventfd, Unix sockets and timers, and ptrace, against the same results as
on Linux.

## Real Linux programs

Programs built on the build machine can be copied in unchanged; `build.sh` brings their shared
libraries along (`add_host_program`). fastfetch is picked up automatically when it's built here:

```sh
sudo apt install cmake make gcc g++
git clone --depth=1 --branch=2.69.0 https://github.com/fastfetch-cli/fastfetch.git ~/src/fastfetch
cmake -S ~/src/fastfetch -B ~/src/fastfetch/build -DCMAKE_BUILD_TYPE=Release -DBUILD_TESTS=OFF
cmake --build ~/src/fastfetch/build -j8
./build.sh
```

## Windows programs

`hello.exe`, `winapi.exe`, `files.exe` and `threads.exe` are real Windows programs, built with
mingw-w64 (the GCC Windows toolchain), and they run when you type their names. They cover the C
runtime, files and directories (`CreateFile`, `FindFirstFile`, ...), threads (`CreateThread`,
events, mutexes, critical sections, waiting) and thread-local storage. Each is built twice: against
`msvcrt.dll` and against the UCRT (`ucrtbase.dll` and its `api-ms-win-crt-*` names), the runtime
Visual Studio programs use; both run. `dlltest.exe` uses its own DLL (`mathlib.dll`), both linked at build
time and through `LoadLibrary`/`GetProcAddress`. `cpp.exe` is C++ (iostream, containers, exceptions thrown
through several functions with destructors running), and `cpp-dll.exe` is the same program using
mingw's own `libstdc++-6.dll` and `libgcc_s_seh-1.dll`. The Windows layer (`windows/`, C++) works like
Windows' own loader plus our own versions of the system DLLs, the same idea as Wine:

- the kernel sees a file starting with `MZ` and runs it through `/bin/winload`, the way it runs a
  `#!` script through its interpreter;
- `winload` maps the `.exe` and the DLLs it uses (found next to it, as on Windows), applies
  relocations, links imports to the program's own DLLs or to our built-in `kernel32.dll`,
  `msvcrt.dll` and `ucrtbase.dll` (written in C++ with the Microsoft calling convention), sets up
  thread-local storage per image, the TEB and PEB (through the `gs` register, as on Windows), runs
  each DLL's `DllMain`, and jumps to the entry point;
- exceptions work the Windows x64 way (`seh.cpp`): `RaiseException` walks the stack with each
  function's unwind tables (`.pdata`/`.xdata`) calling exception handlers, and `RtlUnwindEx` unwinds
  to the catching frame. C++ `throw` and C `__try`/`__except` are built on it.
  `WINLOAD_SEH_DEBUG=1` prints every frame the walks visit;
- a function a program needs but we don't have yet stops it with a message naming the function.

`winload` is an ordinary Linux program, so it runs on Linux (WSL) too: handy for testing.

### Real Windows programs

[BusyBox for Windows](https://frippery.org/busybox/) (`busybox64.exe`, downloaded unchanged) runs
here: its shell with pipelines, loops and `$(...)`, and its tools (`ls`, `grep`, `sed`, `awk`,
`find`, `md5sum`, ...). Put it in `~/src/winapps/` (or set `WINAPPS`) and `build.sh` copies it into
`/bin`. It needed child processes (`CreateProcess`, `_spawnve`, pipes, a `.exe` started from
a `.exe` goes back through `winload`), file mappings, console modes and colors, and many smaller
`kernel32`/`msvcrt`/`advapi32` functions. System DLLs we don't write ourselves (`user32`, `shell32`,
...) load as empty ones, so a program only stops if it actually calls something missing.

Tools for this: `tools/winimports.sh program.exe` lists what a program imports, and
`WINLOAD_TRACE=1` prints every call it makes into our DLLs.

## Editing text

`edit FILE` is a text editor for the terminal, in the spirit of nano: arrows, Home/End and Page
Up/Down move, Ctrl+S saves, Ctrl+Q quits (twice with unsaved changes), Ctrl+F finds, Ctrl+G goes to
a line, Ctrl+Z undoes (a typed word at a time), Ctrl+K cuts a line, Ctrl+C copies one and Ctrl+U
pastes. `textedit` is the same editor in a window, with selection by dragging or shift and the
arrows, double-click to pick a word, and Ctrl+C/X/V/Z/A.

Both keep the text in `user/src/lib/textbuf.zig`, and both share one clipboard: `/dev/clipboard`.
Anything can use it, so text moves between the terminal, the windows and the shell:

```sh
echo -n hello > /dev/clipboard   # then Ctrl+U in edit, or Ctrl+V in textedit
cat /dev/clipboard               # what a window copied
```

## Networking

There's a network card and a stack: Ethernet, ARP, IPv4, ICMP, UDP and TCP.

```sh
ifconfig                       # the card, its address, the gateway
ping -c 3 10.0.2.2             # ARP for the gateway, then echo requests
host example.com               # a DNS lookup: a UDP datagram out, one back
curl https://example.com       # Ubuntu's own curl: DNS, TCP, then TLS
nc example.com 80              # a raw TCP connection; nc -l PORT waits for one
```

`run.sh` gives QEMU a virtio network card on its user-mode network, which puts the machine at
10.0.2.15 behind a gateway at 10.0.2.2 and a name server at 10.0.2.3 — the defaults the stack
starts with, since there's no DHCP yet. `ifconfig ADDRESS NETMASK GATEWAY DNS` changes them.

For programs it's the Linux socket calls: `socket`, `bind`, `listen`, `accept`, `connect`,
`send`/`recv` in all their forms (`sendto`, `recvmsg`, `sendmmsg`...), `shutdown`, `getsockopt`
(with `SO_ERROR` for a connect that didn't wait), non-blocking sockets and `poll`. That's enough
for software written for Linux to just work: `curl` is Ubuntu's own binary, and glibc's own
resolver finds names through `/etc/resolv.conf`. A `SOCK_DGRAM` socket on `IPPROTO_ICMP` is how
`ping` works without being root, as on Linux. `user/src/lib/net.zig` wraps it all for our tools.

- `kernel/src/drivers/virtio_net.rs` is the card: one queue of 256 buffers for it to fill, one of
  frames to send. The card raises its interrupt (its PCI line, through the PIC, level-triggered)
  when frames arrive, so they're dealt with at once: about 75 MB/s from the build machine, where
  waiting for the next timer tick held downloads to 6 MB/s. The timer still polls it too.
- A NETLINK_ROUTE socket answers what devices and addresses there are (`lo`, and `eth0` once the
  network is up), as glibc asks before each name lookup (`kernel/src/net/netlink.rs`).
- `kernel/src/net/` is the stack. ARP learns addresses and holds a packet back until it knows
  where to send it; IP, ICMP and UDP are each about a screenful.
- `kernel/src/net/tcp.rs` is TCP: the handshake both ways, a send buffer resent from the oldest
  unacknowledged byte when the timer runs out (waiting twice as long each time), the other
  side's window, a clean close (and TIME-WAIT), and resets. It keeps things simple where that's
  safe: a segment that arrives out of order is dropped for the sender to resend, and there's no
  congestion control beyond the window.

Not there yet: IPv6, DHCP, and a loopback (`127.0.0.1`). Pinging something beyond the gateway
fails, but that's QEMU's user-mode network not passing ICMP on, not the stack.

### Unix sockets

Programs on the same machine talk through Unix sockets: `socketpair` for two already connected,
or a server that binds a name and clients that connect to it. A name is a socket file (`bind`
makes one; `ls -l` shows it with an `s`), or an "abstract" name that lives only in the kernel.
Streams and datagrams both work, and `SO_PEERCRED` tells a server which process and user is on
the other end. `kernel/src/net/unix.rs` is all of it: a stream connection is two pipes, one each
way, so end-of-file and `EPIPE` behave exactly as they do for pipes. Open files can be passed
along (`SCM_RIGHTS`), on a stream tied to the bytes they were sent with, as Linux does: that's
how a tmux client hands the server its terminal.

### SSH

Ubuntu's own OpenSSH client is in the image: `ssh`, `scp`, `ssh-keygen`, `ssh-agent` and
`ssh-add`.

```sh
ssh-keygen -t ed25519            # a key pair in ~/.ssh (on the disk, so it stays)
ssh you@10.0.2.2                 # log in to the machine QEMU runs on (if it runs an SSH server)
scp notes.txt you@10.0.2.2:      # copy a file there
ssh-agent -a /tmp/agent.sock     # keep keys unlocked; it listens on a Unix socket
export SSH_AUTH_SOCK=/tmp/agent.sock
ssh-add                          # hand it your key
```

`tests/ssh.py` runs an SSH server on the build machine (Ubuntu's `sshd`, as you, on a spare port)
and does all of the above against it, an interactive login included. `/usr/bin` is the same
folder as `/bin`, as on today's Linux distributions, since `scp` starts `/usr/bin/ssh` by that
name.

Ubuntu's SSH server runs inside too, so you can log in to Kite from outside. Its
unprivileged half is shut away in `/run/sshd` with `chroot`, which works as on Linux (`jail-test`).

```sh
ssh-keygen -A            # this machine's host keys (once a boot)
/usr/sbin/sshd           # listens on port 22; run.sh can forward one to it with hostfwd
```

Log in with a key in `/root/.ssh/authorized_keys`: an interactive shell (on a pseudo-terminal),
a command (`ssh root@... uname -a`), or `scp`.

## Trying other programs

Anything on the build machine can be brought along, unchanged, with the libraries it needs:

```sh
EXTRA_PROGRAMS="jq bc sed grep dash less nano make" ./build.sh
```

These all run as they are, which is the point of the whole exercise:

| | |
|---|---|
| `jq`, `bc`, `sed`, `grep` | work on the system's own files |
| `dash` | another shell, loops and all |
| `less`, `nano` | full-screen terminal programs |
| `make` | reads a Makefile and runs the recipes |
| `git`, `fastfetch` | already in the image |
| `busybox64.exe` | a Windows program, through the Windows layer |

Two things to know. Everything in the image is unpacked into the kernel heap at boot, so the
image has to fit in it (`HEAP_SIZE` in `kernel/src/mm/mod.rs`, 256 MiB). And a program that
carries a tree of its own files alongside the binary — Python and its standard library, say —
needs that tree copied in too, which `EXTRA_PROGRAMS` doesn't do yet.

## Archives and packages

`gzip` (with `gunzip` and `zcat`), `tar` and `zip` (with `unzip`) are our own, built on a DEFLATE
of our own in `user/src/lib/deflate.zig`. They write the real formats and read other people's:
`tests/archive.py` checks every one of them both ways round against BusyBox.

```sh
tar -czf etc.tar.gz /etc     # pack        tar -tzf etc.tar.gz   # look inside
tar -xzf etc.tar.gz -C /tmp  # unpack      zip -r notes.zip notes/ ; unzip notes.zip
```

`pkg` installs things and remembers what each one left behind, so it can take it away again:

```sh
pkg info /usr/share/examples/hello_1.0_all.deb   # what's in it
pkg install /usr/share/examples/hello_1.0_all.deb
hello                                            # the program it brought
pkg list ; pkg files hello ; pkg remove hello
```

- **`.deb`** — a Linux package: an `ar` archive of its control and data parts (gzip, xz or zstd),
  unpacked onto the system.
- **`.zip`** — a Windows program kept as it is. It goes into `/opt/NAME`, and each `.exe` gets its
  plain name in `/bin`, so `winapi` runs `/opt/demo/winapi.exe` through the Windows layer.
- **`.exe`** — one Windows program, into `/bin`.

### Ubuntu's packages

`pkg` also installs Ubuntu 24.04's own packages (main and universe, about 70,000), with what they
need, downloaded from archive.ubuntu.com:

```sh
pkg update                    # get Ubuntu's lists (once, and now and then)
pkg search doom               # find things
pkg install chocolate-doom freedoom
chocolate-doom                # it's in /usr/games, on the PATH
pkg remove chocolate-doom
```

They're unpacked into Software's store on the disk (`/var/lib/software/NAME`), so they're
still there after a restart, and linked into place. What the system has itself is never fetched:
its C library, our SDL 2 (so SDL programs draw on `/dev/window` and play through `/dev/dsp`), and
Debian's own tools; a package's libraries are linked into `/usr/lib` only when nothing of that
name is there, so a system library always wins over an older one of Ubuntu's. Maintainer scripts
don't run. (`lib/apt.zig`.)

### Coding agents

`agents install codex` and `agents install opencode` put OpenAI's Codex CLI and opencode, as their
makers ship them for Linux, on the disk the same way (`go/cmd/agents`; they're over 200 MiB each,
too big for the boot image). Codex needs `OPENAI_API_KEY`, opencode one of its providers' keys.
`claude-chat` talks to Claude (see Lumen, below).

## Accounts

The computer starts at a login screen (`user/src/greeter.zig`). Out of the box there's only root,
without a password: started from the ISO, the screen then asks whether to **Try Kite** (the desktop,
as root) or **Install Kite** (the installer's window, over it), and `tests/welcome.py` checks that.
With an account or a password it's a login screen; add people and passwords in Settings ("Add
someone", "Your password"), or on the command line:

```sh
useradd jax        # make one (root only)
passwd jax         # give them a password
su jax             # become them
whoami ; id        # who you are
login              # ask for a name and password
sudo pkg remove x  # one command as root, for administrators, with their own password
```

Administrators are the members of the group `wheel` in `/etc/group`: the account the installer
makes is one, and `useradd -G wheel NAME` makes another. An installed system's root is locked (no
password opens it), so `sudo` is the way to root there, or in the desktop `admin PROGRAM`, which
asks for the password in a window (`user/src/admin.zig`; it leaves the checking to sudo). Software
installs through it, and Settings has **Unlock…** for the network, the name and people's accounts.

An account without a password isn't offered at the login screen, except root's. Accounts, passwords
and homes last over restarts. On an installed system `/etc` and `/home` are simply on the disk. On
the ISO the system's files are unpacked afresh at each start, so a copy of the account files is
kept in `/root/.accounts`, and `/home` is a link to `/root/home`.

Somebody who logs in gets a desktop that runs as them, with a folder of its own in `/run/user`. The
menu at the right of the panel has Lock (the login screen in front of everything until your password
is given), Log Out (ends everything the session started), Restart and Shut Down. Once root has a
password, the console and the serial port ask for one too; before that they're a root shell, as
a thing you're building should have.

Accounts live in `/etc/passwd` and their passwords, hashed, in `/etc/shadow`, which only root can
read. The hashing is sha256crypt (`$5$...`), worked out byte for byte the same as glibc, so a line
copied from a Linux machine works here and the other way round.

The permissions are real, not for show. The kernel gives every process a user and group, checks
mode bits when a file is opened, made, renamed or removed and for every folder on the way to it, keeps
people from ending each other's programs, and honours the set-user-id bit: `su` is owned by
root with that bit set, which is how it reads `/etc/shadow` when you can't. Try it:

```sh
su jax
cat /etc/shadow    # Permission denied
useradd bob        # useradd: only root can add users
```

## The command line

The same layout as Linux:

- `init` (pid 1) shows the welcome text, starts the shell, and starts a new one if it exits.
- `fresh` is the shell (a **fre**estanding **sh**ell: it needs no C library): pipes, `> >> < 2> 2>&1`, `; && ||`, quotes, `$VAR`, `$?`, `~`,
  `cd`/`pwd`/`export`/`unset`/`env`/`exit`/`help`, scripts and `fresh -c` (with arguments: `$1`,
  `$#`, `$*`, `"$@"`), and job control: each command line is a job in its own process group,
  Ctrl+Z stops the one in front, `jobs` lists them, `fg` and `bg` carry them on, `kill` signals
  them (`kill %1`, `kill -KILL 42`), and `&` starts one in the background (which is stopped, as
  on Linux, if it tries to read the terminal). Scripts and `fresh -c` don't do job control, as
  other shells don't: what they run stays in their process group, with their terminal.
- Commands are separate programs, like coreutils: `ls` (with `-l -a -1`, colors, columns), `cat`,
  `echo`, `uname`, `mkdir -p`, `rm -r`, `touch`, `cp [-r]`, `chmod` (octal modes), `clear`.

They're written in Zig as ordinary Linux programs with no libc (`user/src`), so they also run on real
Linux. That keeps them honest: if one works on Linux but not here, the kernel is wrong.

### Pseudo-terminals, script and tmux

A pseudo-terminal is a terminal with a program on each side: opening `/dev/ptmx` makes one, the
program holding it is the "outside" (like the screen and keyboard), and `/dev/pts/N` is the
inside, where a shell runs with everything a terminal gives it: line editing, raw mode, Ctrl+C
for its foreground, a window size (and `SIGWINCH` when it changes), and a hang-up when the
outside goes. Each terminal has its own line discipline (`kernel/src/tty.rs`; the console is one
of them, `kernel/src/pty.rs` makes the others), and each session its controlling terminal, which
`/dev/tty` means.

Ubuntu's own `script` and `tmux` run on them, unchanged:

```sh
script -c 'ls -l' session.txt   # run a command and keep a copy of everything it showed
tmux                            # windows and panes inside the console; Ctrl+B d leaves it running
tmux attach                     # ...and this comes back to it
```

`pty-test` checks the details against Linux, and `tests/terminals.py` drives `script` and `tmux`.

## Apps in windows

Programs can open windows that float over the console, in frames like Lumen's (a flat
title bar with the title in its middle, and round minimize, maximize and red close buttons), with a
soft shadow. They take the colors chosen in Desktop Settings. Titles use Inter, rendered ahead of time into `kernel/src/title-font.bin` by
`user/src/mkatlas.zig` (with the toolkit's TrueType renderer), so the kernel draws them without a
font renderer of its own. Without a desktop the command line stays the whole screen,
and windows sit on top of it; `lumen` starts the desktop (see Lumen, below).

```sh
clock &            # the time, big
calc &             # a calculator (click, or type: 7*6 Enter)
files /etc &       # the file explorer (after Vista's Explorer)
pictures a.jpg &   # a picture viewer (JPEG, PNG)
textedit notes &   # a text editor
eyes &             # two eyes that follow the mouse, after X11's xeyes
widgets &          # a tour of the widgets
textclock &        # a text app in a window
```

The shell keeps the keyboard. Drag a window by its header with the mouse, resize it by any edge or
corner, scroll with the wheel. `run.sh` gives QEMU a virtio tablet, so the pointer
sits exactly under your mouse; without one the PS/2 mouse works too (click into the QEMU window to
use it, Ctrl+Alt+G lets go), but QEMU's idea of where it is can drift from yours. Click a window to give it the keyboard, or press F12 to move the keyboard between
the console and the windows. × closes a window: its program reads end-of-file and exits.
- The kernel composites them (`kernel/src/console.rs`): the console is a layer of pixels, each
  window an image with its frame and shadow, blended together where something changed.

For programs it's a file: opening `/dev/window` makes a window.

- **Graphical**: the `WINDOW_PIXELS` ioctl makes the window a picture of a given size;
  `WINDOW_BLIT` copies a rectangle of the program's pixels into it, and `WINDOW_TITLE` names it.
  Reading returns 16-byte events: pointer motion, button presses and releases, the wheel, keys
  (with codes for arrows and the like, and shift/ctrl), focus, the pointer leaving, and a new size
  when the user resizes the window. Games also get every physical key going down and up, Shift
  and Ctrl included, as its PC scancode.
- **Text**: without that ioctl, what the program writes is drawn as a terminal (escape sequences
  work); xterm's title (`ESC ] 2 ; title BEL`) and resize (`ESC [ 8 ; rows ; cols t`) sequences set
  its title and size, and mouse clicks come back as xterm reports once turned on (`ESC [ ? 1000 h`).

The graphical toolkit (`user/src/lib/gui.zig`, Zig, a working name) is our own, in the spirit of GTK:

- `gui/font.zig` reads TrueType fonts and draws smooth (anti-aliased) text; apps use
  [Inter](https://rsms.me/inter/) (SIL Open Font License), downloaded at build time;
- `gui/canvas.zig` draws rounded rectangles, circles and text into a picture;
- `gui/widgets.zig` has the widgets (labels, buttons, text entries, switches, checkboxes,
  sliders, progress bars, lists, separators, and a text area for many lines) in vertical and
  horizontal boxes that share out the room as the window is resized, with hover, press, keyboard
  focus (Tab), selection and the clipboard, timers and a dark theme like GNOME's.
  `widgets`, `clock`, `calc`, `files` and `textedit` are the examples. Monospaced text uses
  [JetBrains Mono](https://www.jetbrains.com/lp/mono/) (SIL Open Font License).
- `user/src/lib/ui.zig` is the smaller helper for text windows (`textclock`).

## More than one CPU

The kernel starts every CPU the bootloader finds (the boot protocol's MP request), and programs run on all of
them at once: `tests/smp.py` runs four CPU-bound programs on 4 CPUs in about the time one takes
alone. The kernel itself runs on one CPU at a time, under one "big kernel lock" (as Linux had at
first): a CPU takes it coming into the kernel and lets go going back to a program or when it has
nothing to do, so the kernel's code, written for one CPU, stays right. Each CPU has its own GDT,
TSS and scheduler state (`arch/percpu.rs`, reached through GS with `swapgs`), and its local
APIC's timer to take turns; device interrupts go to the first CPU. A CPU with nothing to run
halts, and a thread becoming runnable wakes one with an interrupt (`smp::kick`).

The threads of one program run on several CPUs at once, too. Each CPU records which page tables
it has loaded; when a page is unmapped, made read-only or replaced, the CPU making the change
interrupts the others using those tables and waits until they've forgotten their translations
(`smp::shootdown`) before the page is freed. They do that while waiting for the kernel lock, so
nobody waits on anybody holding it. `fork` first holds the parent's other threads that way, so
none of them writes to a page while it's being shared with the child. A thread that another one
ended (`exit_group`, `exec`) or stopped while it was running elsewhere notices on its next way
into the kernel (`proc::check_in`), brought there by an interrupt; and a page fault that another
thread has already fixed (it copied or mapped the page first) is just tried again.
(`arch/smp.rs` has the details.)

## Booting

Each step of the boot says how it went, the way Linux distributions show it: `[  OK  ]` when it
worked, `[ WARN ]` when the system carries on without it (no disk: /root lasts only until a
reboot; no network card), `[FAILED]` when it didn't. The kernel reports memory, the screen, the
clock, the machine (SMBIOS), the root file system, the disk, the network (card, address, gateway,
DNS), mounting /root, the pointer and interrupts, then starting init as pid 1; init reports the
shell and the desktop, with their pids.

Then init starts the login screen. The boot menu's second entry, "command line only", puts
`text` on the kernel command line (`/proc/cmdline`), and init leaves the console as it is; so does
turning off "Start with the login screen" in Settings. The tests boot with `text` too:
`tests/machine.py` adds it through QEMU's fw_cfg (`opt/kite/cmdline`), which the kernel
reads on top of the bootloader's command line.

`reboot` and `poweroff` (root's) do what the menus do: everything gets a moment to end, then the
kernel restarts the machine or switches it off through ACPI (`kernel/src/arch/power.rs`).

### The bootloader

With UEFI firmware, Kite starts itself: `boot/` (Zig) is a UEFI program that shows the boot menu,
reads the kernel and the boot archive, sets up page tables, wakes the other processors and hands
over. The menu also has Firmware Settings and Shut Down; a key stops its countdown, and when
something can't be started it says what. It finds its files on the FAT partition it came from (an
installed system) or reads them from the ISO 9660 file system around it (a CD, or a USB stick the
ISO was written to with `dd`). It draws the same picture as the kernel's boot splash, so one turns
into the other; the kite in both is `kernel/src/kite.svg` (run `tools/mark.py` after changing it).

It speaks the [Limine boot protocol](https://github.com/Limine-Bootloader/limine-protocol) (base
revisions 5 and 6, x86-64) and reads `limine.conf`, so the kernel can't tell it from Limine, which
still starts the ISO on computers without UEFI. It isn't signed: Secure Boot must be off.
`./run.sh --uefi` starts the ISO with it, and `tests/bootloader.py` checks it.

## Installing on a disk

`install` puts Kite on a disk so it starts without the ISO (with UEFI firmware): in a
window ("Install Kite" on the ISO's first screen and in the Apps menu), or `install --list` and `install /dev/vdb` on the command line. The disk
gets a GPT partition table with an EFI system partition (FAT32: Kite's bootloader, its
configuration and the kernel) and an ext2 partition named "Kite system" holding every file of the
system: the installer mounts it and copies the boot archive into it, entry by entry, with its
permissions. It won't touch a disk the running system is using. The GPT, FAT32 and an empty ext2
are written by our own code (`user/src/installer/`), the files through the kernel's ext2, and
`tests/install.py` checks them with sgdisk, e2fsck, debugfs and mtools, then boots the disk alone
with OVMF and checks that changes in `/etc` and `/root` outlast a restart.

On a disk that has Kite already the installer offers to **update** it (`install --update /dev/vdb`
does the same). The new system's files take the old ones' places one by one, each written beside the
old one and renamed over it. `/var/lib/kite/files` lists what the system came with, with checksums:
a file in `/etc` or `/root` that isn't as listed was changed by somebody and stays, and files that
the new system no longer has go. Homes, accounts and Software's store aren't in the archive, so
nothing touches them. The kernel and the bootloader come last; cut short, doing it again finishes
it. `tests/update.py` checks all that, with the power going halfway too.

The installed system's bootloader loads no boot archive, and that's how the kernel tells it from
the ISO: without one it mounts the "Kite system" partition as `/`, and keeps `/dev`, `/proc`,
`/sys`, `/tmp`, `/run` and `/boot` in memory (`fs::mount_root`; what's mounted where is a table the
path lookup checks, shown in `/proc/mounts`). With one, it unpacks it into memory as before and
mounts /root from a "Kite home" GPT partition when there is one (what earlier installers made),
else a disk that's ext2 as a whole. Either way it finds every virtio disk (`/dev/vda`,
`/dev/vdb`..., read and written in whole sectors) and shows what the bootloader loaded as
`/boot/kernel` (and `/boot/initramfs.cpio`, the installer's source). Root can `mount` an ext2
partition (`/dev/vdb2`) or disk, or an empty tmpfs, anywhere, and `umount` it.

## Lumen (Wayland)

Lumen is Kite's desktop, a Wayland compositor (`user/src/lumen/`, Zig): it starts when you log in.
Programs that speak Wayland connect to it and show their windows: our own,
and Linux's (GTK 3 and GTK 4 apps run unchanged: see GTK below). To the
kernel it's one window under all others, with the *desktop* role (`WINDOW_ROLE`); it draws the
others into it, and passes on the pointer and keyboard. (The login screen's window has the *lock*
role, root's only: over everything, with the whole keyboard.) From the command line:

```sh
lumen               # Lumen and its panel; start apps from the Apps menu
lumen sketch        # ...and the Go drawing app in it (click to draw; r g b w colors, c clears, q quits)
```

- It speaks the core protocol (compositor, subsurfaces, shared-memory buffers, output, seat with
  pointer and keyboard), xdg-shell (windows and popup menus) and xdg-decoration: windows that ask
  get Lumen's title bar, with minimize, maximize and close buttons; the others (GTK) draw their own. Drag a
  title bar to move a window, its edges to resize it.
- Keys: the kernel reports characters, so Lumen turns them back into keys of a US keyboard and
  hands clients a US keymap.
- The pointer goes to the surface under it that takes it: a surface's input region
  (`wl_surface.set_input_region`) says where, so a click on a subsurface that takes none goes to
  the window under it. (Firefox draws its pages into such a subsurface; GTK listens on the window.)
- The panel (`go/cmd/panel`, Go), which Lumen starts: a bar along the top with the Apps menu, a
  button for each window (click to bring it forward, again to minimize it) and the clock. Lumen
  speaks the two protocols wlroots desktops use for this, so other panels work too:
  wlr-layer-shell (surfaces fixed to screen edges, which keep windows out of their strip) and
  wlr-foreign-toplevel-management (the list of windows, to activate, minimize, maximize, close).
- Our own apps run inside it: the toolkit (`lib/gui`) makes Wayland windows when
  `$WAYLAND_DISPLAY` is set, which it is for everything Lumen and the panel start
  (`lib/gui/wayland.zig`; `GUI_BACKEND=window` keeps `/dev/window`, `GUI_FONT` picks the font).
  Files, Calculator, Text Editor, Software, Pictures and the rest get Lumen's title bar and a
  button in the panel.
- Terminal draws its own text inside Lumen (`terminal/view.zig`, with the terminal emulator in
  `lib/vt.zig`: xterm's codes, 16/256/24-bit colors, the alternate screen for full-screen programs,
  line drawing, scrollback with the wheel or Shift+Page Up/Down). Select text with the mouse to
  copy it; Ctrl+Shift+C copies, Ctrl+Shift+V or the middle button pastes. It sets
  `TERM=xterm-256color`. Outside Lumen it's still the kernel's text window.
- Copy and paste: Lumen speaks Wayland's clipboard (wl_data_device) and keeps what's copied in the
  kernel's `/dev/clipboard`, so Wayland apps (GTK too), our own apps and Terminal all share it,
  inside Lumen and out.
- The wallpaper is one of 15 photos, landscapes and night cities from Wikimedia Commons: pick one in
  Desktop Settings, or "Next Wallpaper" in the Apps menu. They're JPEG files in
  `/usr/share/backgrounds` (with small copies in `thumbs/`); any `.jpg` put there can be picked.
  Our own decoder reads them, `user/src/lib/jpeg.zig` (baseline JPEG, any color sampling, restart
  markers; not progressive); `jpegcheck` (built on the build machine only) compares its output
  with another decoder's.
- What you pick is kept in `~/.config/lumen.conf`, each person's own.
- Games and apps installed with Software get columns of their own in the Apps menu.
- Polaris (`go/cmd/polaris`, Go) is the web browser: an address bar (addresses, or searches that
  go to DuckDuckGo Lite), back, forward, reload, and pages laid out from their HTML (headings,
  paragraphs, lists, links, preformatted text, tables as rows, pictures that are pages of their
  own), over QEMU's network with Go's own HTTP and TLS. No JavaScript or CSS: text-first sites
  (Wikipedia, text.npr.org, lite.cnn.com, Hacker News) read best.
- `claude-chat` (`go/cmd/claude-chat`, Go, the official Anthropic SDK) talks with Claude in the
  terminal. Put an API key in
  `/root/.config/anthropic/api-key` (or `$ANTHROPIC_API_KEY`). Replies stream in; `/reset`,
  `/model`, `/effort`; Ctrl+C stops a reply. It uses Claude Opus 5.5 with the API's server-side
  refusal fallback on.
- System Monitor (`sysmon`): how busy the processors are and how much memory is used, and every
  process with its share of a processor, from `/proc` (the kernel counts each CPU's ticks as busy
  or idle, and each process's); select one to end or force-quit it. Settings (`settings`): about
  this computer, the network's addresses (changed through the kernel), the computer's name, the
  date and time, your password, new people, and whether the login screen starts. Desktop Settings (`desktop-settings`): the wallpaper
  and accent color, light or dark title bars, a 12- or 24-hour clock, and the
  volume. Lumen and the panel pick changes up within a second.
- Polaris shows pictures in pages (PNG, JPEG, GIF, WebP, loaded after the text), forms (text
  boxes, buttons and drop-downs, sent with GET or POST; Tab goes from box to box), and centered
  text. It asks for sites' mobile pages, which read better without CSS.
- Without `/dev/window` (on a Linux PC, say), or with `LUMEN_HEADLESS=1`, it draws into memory and
  takes commands on its standard input (`motion X Y`, `press 1`, `release 1`, `key c`,
  `shot file.ppm`, `quit`), which is how it's tested against real Linux clients.
- `go/wayland` is a Wayland client in pure Go (no cgo, no libwayland): windows, layer surfaces,
  the window list; `go/ui` draws text (golang.org/x/image, vendored) and icons. `build.sh` builds
  the Go programs when Go is installed.

## Sound

`run.sh` gives QEMU a virtio sound card, played through PipeWire (`AUDIO=pa ./run.sh` for
PulseAudio, `AUDIO=none` for a silent one). The kernel drives it (`drivers/virtio_snd.rs`) and
offers OSS's `/dev/dsp` and `/dev/mixer`, the oldest and simplest Linux sound interface
(`audio.rs`): programs say how their samples are (8- or 16-bit, mono or stereo, any rate) and
the kernel resamples them to the card's 48 kHz stereo and applies the volume. Our SDL 2 plays
through it, so Doom has sound.

```sh
play --tone 440 1000          # a second of A
play song.wav                 # PCM WAV files
play --volume 60              # the volume (also in Desktop Settings)
```

Recording isn't there yet.

## Doom

Chocolate Doom runs: Ubuntu's own `chocolate-doom`, unchanged, playing
[Freedoom](https://freedoom.github.io/) (a free game for the Doom engine).

```sh
doom                    # Freedoom: Phase 1 in a window
doom -timedemo demo1    # play the first demo as fast as it goes, and say how fast
```

Click the window to give it the keyboard (in the demo, the click also opens the menu); arrows walk
and turn, Ctrl fires, Space opens doors, Esc is the menu. Saves and settings go in
`~/.local/share/chocolate-doom`, on the disk. There is no sound yet (no sound card driver).

It draws through SDL 2, the library most Linux games use. `sdl2/` holds a video driver for our
windows (`SDL_kitevideo.c`: pixels go out with `WINDOW_BLIT`, events come back as SDL's mouse,
keyboard and window events), and `sdl2/build.sh` builds SDL 2.30.0 with only that in it. The result
answers to the same name and has the same functions as Ubuntu's `libSDL2-2.0.so.0`, so programs
built for Ubuntu load it instead. `build.sh` adds Doom when the build machine has it:

```sh
sudo apt install chocolate-doom freedoom cmake make gcc
./build.sh
```

## Software: games and apps

Software (in the Apps menu, or `software &`) installs games and apps: pick one, press Install,
and Play or Open starts it. Text-mode ones open in a Terminal window. What's installed shows up
in the Apps menu too, and stays installed after a restart.

| Games | |
|---|---|
| Neverball, Neverputt | tilt the floor to roll a ball through 3D mazes; miniature golf on its courses |
| Armagetron Advanced | light cycles in 3D, as in *Tron*: make the others crash into your wall |
| FooBillard++ | pool, carom and snooker in 3D, against a friend or the computer |
| Crispy Doom | Doom in 3D at a higher resolution, playing Freedoom |
| Freedoom: Phase 2 | 32 more levels, for Doom II's engine (`doom -iwad …/freedoom2.wad`) |
| LBreakoutHD | bricks, paddle and ball, with bonuses and a hundred levels |
| Kobo Deluxe | fly round space stations and blow them up from the inside |
| NetHack | the Dungeons of Doom, in a terminal |
| Bastet, nSnake, Moon Buggy, nInvaders, Greed | falling blocks, snake, a moon buggy, space invaders, a numbers maze |
| BSD Games | Tetris, Robots, Worm, Backgammon, Trek and twenty more |

and four apps: nano (a text editor), CMatrix, 3D Cube (the spinning-cube graphics demo, with
`vkcube` for the Vulkan version), and MangoHud (an FPS and performance overlay for games). From
the shell:

```sh
pkg available           # what there is
pkg get neverball       # download and install it (and whatever it depends on): it says what it
                        # will install and how much, then a progress bar for each, and the time
neverball               # (games go in /usr/games, which is on PATH)
pkg remove neverball
```

They're Ubuntu 24.04's own packages, unchanged. `software/build.py` (run by `build.sh`) downloads
the .debs named in `software/packages.toml` (never installing them on the build machine), keeps
their files, adds the libraries their programs need that the system doesn't have, and writes one
`.tar.gz` per game into `out/software` with an index, icons, and the source package each came from
(`sources.txt`). Off Ubuntu it does that inside one (`software/build-in-container.sh`), with podman
or just a user namespace.

Kite downloads them from GitHub: the files of the release called
[software](https://github.com/XenoTechWorks/Kite/releases/tag/software), which the
`software` workflow builds against the latest Kite ISO and puts there (`software/publish.sh`; it's
started by hand, after a Kite release). They come over HTTPS (`user/src/lib/http.zig`: Zig's TLS
client and the usual certificate authorities; a server that can't prove its name is refused, and so
is a redirect from https to http), and a package whose SHA-256 isn't the index's is thrown away.
So the computer's clock has to be about right: certificates have dates.

When there's an `out/software`, `run.sh` serves it on port 8086 instead, which QEMU's network shows
the guest as `10.0.2.2:8086`, and says so on the kernel's command line (`software=URL`). `server=URL`
in `/root/.config/software.conf` beats both.

A package can `depend` on another (the 3D games all depend on `mesa`, below): `pkg get` installs
whatever's missing first, and `pkg remove` refuses to take away one that something else still
needs.

An installed package is unpacked onto the disk, into `/var/lib/software/NAME`, and the paths it
names become symlinks into it (`/usr/games/nethack`, its folder in `/usr/lib/games`, ...). On an
installed system all of that stays put. On the ISO the root file system is rebuilt from the boot
archive every boot: there `/var/lib/software` is a link to `/root/.local/software` (on the disk),
and init links the packages in again. A file
two packages both have (ncurses, which neither the system nor most games bring) comes from
whichever was installed first, and passes to the other when that one is removed.

The SDL games draw through our SDL 2 (see Doom); there is no sound yet, so SDL's silent audio
driver stands in and games that need audio to start still do. Steam doesn't run (it's 32-bit, and
needs X11 underneath).

### GTK

GTK 3 and GTK 4 are both in the `gtk` package, side by side, as on any Linux distribution:
apps built with GTK 3 (older ones, Budgie, Thunar, GIMP 2) load one, apps built with GTK 4 (newer
ones) the other. It's Ubuntu's GTK, unchanged, with what Ubuntu's install scripts would have made
(`software/gtk/build.sh`): the compiled settings schemas, the MIME database and image loaders' list
(without them no SVG icon loads, and GTK 3 quits over the first), the icon caches, and the keyboard
layouts (GTK builds a US keymap from them at start and crashes without). GTK 3 apps get the
adw-gtk3 theme, so they look like GTK 4's Adwaita; both are dark, in Inter.

```sh
pkg get gtk gtk3-demo gtk4-demo    # the demos only add Apps-menu entries; GTK brings them
gtk3-demo; gtk4-demo; gtk4-widget-factory
```

Lumen starts apps with `GDK_BACKEND=wayland` (there's no X11), `GSK_RENDERER=cairo` (drawing with
the processor) and `NO_AT_BRIDGE=1` and `GTK_A11Y=none` (there's no accessibility bus, AT-SPI, on
D-Bus yet); from the serial console, export them yourself. There's no settings portal either, so
GTK reads its defaults from GSettings (the package's `50_kite.gschema.override`). `tests/gtk.py`
installs it, opens both demos and checks they stay.

### D-Bus, dconf and libpeas

What GNOME-style desktops and apps (Budgie among them) are built on, each a package in Software:

- `dbus`: Ubuntu's D-Bus 1.14. When it's installed, Lumen starts a session bus at login, at
  `$XDG_RUNTIME_DIR/bus`, and gives apps `DBUS_SESSION_BUS_ADDRESS`; it ends with the session,
  like everything Lumen starts. There's a system bus too, at `/run/dbus/system_bus_socket`, for
  programs that serve the whole computer (Flatpak asks it about parental controls before running
  an app): init starts it at boot, and installing `dbus` starts it at once. It starts as root and
  becomes `messagebus` (uid 101, an account without a login). What D-Bus needs from the kernel:
  file descriptors and `SO_PEERCRED` over Unix sockets, `capget` and `capset` (it drops root's
  capabilities, which Kite answers but doesn't keep), and `/etc/machine-id`, which init makes at
  boot when it's missing (random; on the ISO, new each boot).
- `dconf`: where GSettings keeps what people change, `~/.config/dconf/user`, written by
  `dconf-service`, which the bus starts when it's first asked for. With it come `dconf`, and GLib's
  `gsettings`, `gdbus` and `gio`. Before anything is changed, a setting is its default (for GTK's,
  the `gtk` package's).
- `libpeas`: the plugin loader, versions 2 (Budgie 10.10's applets) and 1 (older apps).
  `peas-check` loads a small C plugin through libpeas 2 (`software/libpeas/hello.c`) and says
  whether it worked. Ubuntu 24.04's libpeas 2 is 2.0.1, which may be older than Budgie 10.10 wants.

```sh
pkg get dbus dconf libpeas         # then log out and in again, for the bus
gsettings set org.gnome.desktop.interface font-name 'Inter 12'
dconf dump /
peas-check
```

`tests/dbus.py` installs them, logs in, and checks both buses (the system bus as `messagebus`, and
again after a restart), a setting kept through dconf, the plugin, and that a GTK 4 app still opens.

### Budgie's panel

Budgie 10.10, the Wayland version of Budgie's desktop, is the `budgie` package: built from its
release (`software/budgie/build.sh`), on libxfce4windowing 4.20 (Ubuntu 24.04's is older than
Budgie needs), with GTK 3, D-Bus, dconf and libpeas from their packages. Lumen stays the
compositor; `budgie-panel` is a panel inside it, through the layer-shell protocol (Lumen's own
panel is at the top, Budgie's along the bottom):

```sh
pkg get budgie
budgie-panel &       # from a terminal in Lumen
```

Lumen starts D-Bus's session bus for its programs as soon as the `dbus` package is there, also
when it's installed after logging in. Kite's apps, and every app installed with Software, have a
`.desktop` file (`/usr/share/applications/kite-*.desktop`, made by `build.sh` and
`software/build.py`), so Budgie's menu lists them; Lumen puts Flatpak's folders in
`XDG_DATA_DIRS`, so Flatpak's apps are there too.

Its default layout comes up: the app menu, notifications, sound, the clock and power. What isn't
there yet: services Budgie talks to but Kite doesn't have (UPower for the battery,
AccountsService for the user menu, a notification server, a session manager) only cost their
applets; the battery applet crashed the whole panel without UPower, which our
`software/budgie/upower-missing.patch` fixes. Lumen doesn't have the workspace protocol either, so
there's no workspace switcher. `budgie-daemon`, `budgie-desktop-settings` and the other programs
are installed but not tried. `tests/budgie.py` installs it, starts the panel and checks it stays.

### Flatpak and sandboxes

The `flatpak` package is Flatpak 1.14 with bubblewrap, the sandbox it runs every app in, and
xdg-dbus-proxy. With no network, `tests/flatpak.py` makes a tiny runtime and app with Flatpak's own
tools, installs them from a local repository, and runs the app: it gets its own files at `/app`,
its own `/proc`, a seccomp filter and no new privileges, and doesn't see the system's programs or
the user's files. From Flathub (`flatpak remote-add flathub ...`) it's the same, but runtimes are
hundreds of megabytes, and the apps they hold are untried.

What the kernel has for it (`tests/sandbox.c`, run as `sandbox-test`, does each as an ordinary
user, and also passes on Linux):

- **Mount namespaces**: `unshare(CLONE_NEWNS)` or `clone` with it gives a process a copy of the
  mount table that only it and its children use. In one, bind mounts (`MS_BIND`, `MS_REC`, of
  folders and files), `tmpfs`, `proc`, `devpts` and `sysfs` can be mounted, `pivot_root` makes a
  new root (bubblewrap's `pivot_root(".", ".")` included), and `umount2(MNT_DETACH)` takes a whole
  tree away (what's still open in it stays usable, as on Linux). `/proc/<pid>/mountinfo` shows the
  table. What's open moves along when `pivot_root` moves the mounts under it.
- **User namespaces**: anyone may make one, and then mount in a namespace of their own. Ids aren't
  mapped: writing `uid_map` is accepted and changes nothing, so inside, everyone is who they were.
- **seccomp**: filters (classic BPF, as libseccomp makes them) decide every system call: let it
  through, fail it with an error, or end the process. Children inherit them, past `exec`.
  `PR_SET_NO_NEW_PRIVS` is kept too.
- **Netlink**, just enough for bubblewrap to bring up the loopback device in a network namespace.

What makes Kite's sandboxes weaker than Linux's, for now: read-only mounts aren't read-only (the
flag is accepted, but files can be written if their permissions allow it, so an app can change its
own runtime in a user installation), and PID, network, IPC, UTS and cgroup namespaces are accepted
but not kept apart: a sandboxed app sees every process and shares the network. Flatpak's apps
aren't in the Apps menu yet, and there are no portals (the file chooser and the like).

### Firefox

The `firefox` package is Mozilla's own build of Firefox ESR, unchanged
(`software/firefox/build.sh` downloads it and checks it against the SHA-256 Mozilla publishes). A
policy turns off what doesn't apply: updating itself (Software does that), telemetry, and asking
to be the default browser. It draws through Wayland into Lumen, with GTK 3 from the `gtk` package.

```sh
pkg get firefox
firefox https://en.wikipedia.org &     # from a terminal in Lumen, or from the Apps menu
```

Pages load over HTTPS with JavaScript, CSS and pictures; tabs, the address bar, the mouse and the
keyboard work. Its tab processes run in Firefox's own sandbox: seccomp filters (calls they may not
make raise SIGSYS, with the details Firefox's handler reads, so it can ask the main process to
open files for them), their own namespaces, and a chroot into an empty folder. What Firefox needed
from the kernel: `fork` without copying (below), `/proc/<pid>/maps` and `fdinfo`, `/dev/shm`,
and a few calls (`sched_get_priority_min`/`max`, `ioprio_get`/`set`, `getpriority`, `readahead`,
`fadvise64`). Fonts: web pages' sans-serif and serif are Inter, monospace is JetBrains Mono
(`/etc/fonts/conf.d/50-kite.conf`, from the `gtk` package).

`fork` doesn't copy a process's memory: parent and child share its pages, read-only, and the first
to write to one gets its own copy (copy-on-write; `mm/paging.rs`, counted in `mm/shared.rs`).
Firefox's main process starts each tab process that way while holding hundreds of megabytes;
copying them all ran out of memory after two or three. `tests/cow.c` (run as `cow-test`) checks
that each side keeps only its own writes, the kernel's too.

Under QEMU with KVM and 4 CPUs, a first start shows a page in about 3.5 seconds. It used to take
minutes with every CPU busy. Sampling each CPU's instruction pointer through QEMU's monitor
(`info registers -a`, many times a second, kernel addresses looked up with `nm`) found these
causes, each fixed:

- **The kernel heap.** 71% of the time went to waiting for the big kernel lock while one CPU
  walked the heap's single list of free holes, grown to thousands of entries. Blocks of up to
  4 KiB now come from free lists by size (`mm/heap.rs`).
- **Waking everyone.** Every `wake_all` (a pipe, socket or eventfd write) woke every sleeping
  thread, including the hundred or so Firefox threads waiting on futexes, only for them to go
  back to sleep. Futex waiters are now woken only by a futex wake, a signal or their deadline.
- **Idle CPUs sleeping through wakeups.** A CPU with nothing to run halts until an interrupt, and
  nothing interrupted it when a thread became runnable: it noticed at its next timer tick, up to
  10 ms later. Now `proc::ready` sends an idle CPU an interrupt to wake it (`smp::kick`; the first
  CPU's local APIC is turned on for that, with the PIC still coming through it).
- **One CPU per program.** The threads of one program took turns on one CPU. They run on
  several at once now (see "More than one CPU").
- **Building /proc.** Every look into /proc (Firefox reads /proc/self/... all the time) built
  the whole tree: a folder per process, a folder per thread in each, a link per open file in
  each of those. Each `openat` held the kernel lock for half a millisecond. Now a lookup builds
  only the folder it goes through (`Kind::ProcProcess`, `Kind::ProcTasks`); listing /proc still
  shows everything.
- **Copying files in whole.** `mmap` of a file (every shared library, and Firefox's `omni.ja`)
  copied all of it in at once, in every process. Now a file mapping is a record in its address
  space (`AddressSpace::files`) and pages marked as waiting for it; the first touch of one reads
  it and the next fifteen that wait too, 64 KiB in one go.

With the first two fixes the page showed after about 14 seconds, the third brought it to 9, the
fourth to 7, the fifth to 5.5 and the sixth to 3.5. Faster starts uncovered a hang in `/proc/<pid>/fdinfo`: building it waited for
each file's offset lock, which a read holds while it runs, under the big kernel lock; a busy file
now shows position 0 there. What's left holding the kernel lock longest: writes to ext2 (each one
writes its data, the inode and changed metadata to the disk before it returns, polling the disk
with the lock held). That's what keeps the disk whole when the power goes (`tests/powercut.py`),
so it stays; only writes that change nothing are left out: an overwrite inside a file in the same
second as the last one leaves its inode as it was on the disk, so the inode isn't written again.

The first start shows Firefox's "Welcome" dialog with its terms of use: Continue closes it.
`tests/firefox.py` installs it, shows a page served from the test machine, clicks its button,
presses a key, and checks the sandboxed processes didn't crash.

### OpenGL and Vulkan

The 3D games draw with real OpenGL and Vulkan — there's no GPU, so both are the processor doing
the work, through Mesa: **llvmpipe** for OpenGL, **lavapipe** for Vulkan, both using LLVM to turn
shaders into machine code at run time. They're in the `mesa` package (installed automatically by
anything that needs it), along with `libGL.so.1` (so programs built for Ubuntu link straight to
it) and two small demos:

```sh
pkg get mesa
glcube    # a lit, spinning cube with OpenGL
vkcube    # the same with Vulkan
```

It's also in Software as **3D Cube** (install it and press Play), which brings Mesa and runs
`cube` (the same as `glcube`).

**MangoHud** (in Software, or `pkg get mangohud`) draws the FPS, frame time and other performance
numbers over a game. Its Vulkan layer is implicit and comes on with `MANGOHUD=1`; for OpenGL it
preloads its library. In Software, Play runs `vkcube` with it; from the shell, `mangohud GAME`
runs any game with the overlay:

```sh
pkg get mangohud
mangohud vkcube
```

For Vulkan, the launcher turns off our always-on present layer and enables both layers itself,
MangoHud first: layers are called in the order they're enabled, and MangoHud has to draw before
the present layer copies the picture to the window.

MangoHud reads `/proc/self/map_files/` when it starts (and stops if it isn't there): a link per
file mapping, named by its addresses, to the file. The kernel keeps the path with each file
mapping it makes, and exec names the pages it copies the program and its dynamic linker into,
which also puts their names and offsets in `/proc/<pid>/maps`.

Our SDL video driver (`sdl2/SDL_kitevideo.c`) supplies both. For OpenGL, an `SDL_GLContext` is an
OSMesa context bound to a buffer the size of the window, and swapping sends that buffer to the
window like any other picture. Vulkan is trickier: lavapipe can draw, but it only *presents* to
X11, Wayland or nowhere (a "headless" surface, which is what our driver asks for) — so a Vulkan
layer, `VK_LAYER_KITE_present` (`software/mesa/present_layer.c`), sits in front of every Vulkan
program, copies each presented picture out of its swapchain image, and sends that to the window
instead.

A window that asks to go fullscreen gets the biggest window there can be (there's no taking the
screen from the desktop), which is also what the display reports its size as — so a program that
sizes itself to the display fits in a window exactly.

Games with real OpenGL needed two more kernel pieces: `memfd_create` and `MAP_SHARED` (lavapipe
keeps buffers this way, mapped more than once, and a child can see a parent's write to one
instantly — `fs/memfile.rs`, `mm/shared.rs`), and a fix to a bug the games found: a thread's own
`PROT_NONE` reservation (glibc gives each one a guard region for its stack and arena before it
asks for real memory) was getting mistaken for an unmapped stack page and silently "fixed" with a
spare one, corrupting it. Reservations now carry their own mark in the page table
(`mm/paging.rs`'s `RESERVED` bit) so the two are never confused (`tests/anonmem.c`). The same
mark, kept with the access a page will have, now also stands for anonymous memory that hasn't
been touched yet: `mmap` and `brk` hand out addresses only, and each page is made (zeroed) the
first time the program, or a system call on its behalf, touches it. A file's mapping works the
same way, its pages read from the file as they're first touched.
`madvise(MADV_DONTNEED)` turns a private page back into one of those: it reads as zeros (or the
file) when next touched. Go relies on that: it gives memory back this way and later takes it as
zeroed, so when madvise did nothing, old contents (a window's pixels) turned up in its new objects
and Kite's panel crashed with nonsense values. `MADV_FREE` stays advice: its pages may keep what
they held until memory runs short, which is never here. `tests/pagerace.c` (run by
`tests/smp.py`) has threads on every CPU mapping, moving, giving back and unmapping memory while
each checks its pages still hold only its own data.

## Layout

```
boot/            the UEFI bootloader (Zig)
kernel/          the kernel (Rust)
  src/arch/        x86-64: GDT, interrupts, syscall entry, PIC/timer, serial
  src/mm/          physical pages, page tables, kernel heap (heap.rs), safe access to user memory
  src/fs/          the VFS, ext2, /proc, /sys, the initramfs reader, pipes
  src/drivers/     PCI, virtio (the disk, the tablet for the pointer, the network card)
  src/net/         Ethernet, ARP, IPv4, ICMP, UDP, TCP, sockets, and Unix sockets
  src/proc/        processes, scheduler, fork/exec/wait, the ELF loader
  src/sys/         the Linux system calls
  src/tty.rs       terminal line discipline
  src/term.rs      a terminal: character cells and escape sequences
  src/console.rs   the screen: the console and windows over it, composited; the pointer
  src/keyboard.rs, src/mouse.rs   PS/2 keyboard and mouse
user/src/        init, the shell, the commands and apps (Zig); lib/gui is the toolkit,
                 lumen.zig and lumen/ the desktop, greeter.zig the login screen
windows/src/     the Windows layer: PE loader, kernel32, msvcrt (C++)
sdl2/            SDL 2's video driver for our windows, and the script that builds SDL with it
rootfs/          files copied into the root file system (/etc ...)
disk/            what a new disk starts with (out/disk.img is made from it once)
tests/           test programs (C, and Windows ones in windows/) and the test scripts:
                 smoke.py, persist.py, windows.py, edit.py, textedit.py, archive.py,
                 pkg.py, accounts.py, net.py, tcp.py, ssh.py, terminals.py, gdb.py, doom.py,
                 bootloader.py, login.py, lumen.py, boot.py, install.py, smp.py, files.py, session.sh; events.c is events-test, ptys.c pty-test, jail.c jail-test,
                 trace.c trace-test
```

## Building and running

In Linux (WSL Ubuntu 24.04 works):

```sh
# once: tools
sudo apt install qemu-system-x86 ovmf xorriso cpio gcc g++ cmake golang gcc-mingw-w64-x86-64
# (Arch: sudo pacman -S rustup go qemu-desktop edk2-ovmf libisoburn cpio gcc cmake mingw-w64-gcc gptfdisk mtools)
# (mingw-w64 is only for the Windows test programs: without it they're left out)
rustup toolchain install nightly --component rust-src --target x86_64-unknown-none
# Zig 0.17 in ~/tools/zig-x86_64-linux-0.17.0 (or set ZIG=/path/to/zig)
git clone --depth=1 --branch=v11.2.1-binary https://codeberg.org/Limine/Limine.git ~/tools/limine
make -C ~/tools/limine

./build.sh            # out/kite.iso
./run.sh              # boot it in a QEMU window (serial log: out/serial.log), with out/disk.img:
                      # your files and installed packages, as you left them
./run.sh --fresh      # the same with a new, empty home disk, thrown away afterwards
./run.sh --uefi       # the same through UEFI firmware and our own bootloader (needs OVMF: ovmf or edk2-ovmf)
./run.sh --vscode     # screen in a browser tab (VSCodium: Simple Browser) through noVNC in out/novnc
./run.sh --text       # no window, no desktop: use the shell right here, over the serial port
./run.sh --installed disk.img   # boot a disk `install` set up (UEFI); CPUS=n picks how many CPUs (4)
```

If the desktop feels slow, check the `QEMU:` line it prints: it should say KVM, not TCG. `CPUS=2`
often feels smoother than 4 (the kernel has one big lock), and on Wayland `DISPLAY_BACKEND=sdl`
or `DISPLAY_BACKEND=gtk,gl=on` can help. In a tiling window manager, keep QEMU's window at
1280x800 (floating) so the guest isn't scaled; `DISPLAY_BACKEND=gtk,zoom-to-fit=off` also stops
QEMU from scaling it. `MEM=2G` gives Mesa and games more room.

```sh
python3 tests/smoke.py    # boot, run commands one after another, check the answers
python3 tests/persist.py  # save files and a git repo, reboot, find them again
python3 tests/windows.py  # open text and graphical windows, use them with the mouse
python3 tests/edit.py     # type in the text editor, undo, cut and paste, save
python3 tests/textedit.py # the same in a window, through the shared clipboard
python3 tests/archive.py  # gzip, tar and zip, checked against BusyBox both ways
python3 tests/pkg.py      # a real .deb, and a Windows program in a .zip, on and off again
python3 tests/accounts.py # a user, a password, and what they're not allowed to do
python3 tests/net.py      # the card, ping through ARP, and a DNS lookup
python3 tests/tcp.py      # curl over TCP (a big file byte for byte), a server in the guest, HTTPS
python3 tests/ssh.py      # ssh, scp and ssh-agent against an SSH server on this machine
python3 tests/terminals.py # script and tmux, in pseudo-terminals, and job control
python3 tests/gdb.py      # gdb: breakpoints, a step, attaching (in an image built WITH_GDB=1)
python3 tests/doom.py     # Doom's demo, timed, then quitting it from its menu
python3 tests/bootloader.py # our bootloader: from CD and USB, 1 to 8 CPUs, its menu, a missing file
python3 tests/login.py    # the login screen: passwords, lock, log out, restart, shut down
python3 tests/lumen.py    # the desktop: sound, the panel, apps opening in it
python3 tests/boot.py     # the boot messages, the splash, the login screen, and turning that off
python3 tests/install.py  # install onto a blank disk, check it from outside, boot it with UEFI
python3 tests/installer_window.py # the same through the installer's window, step by step
python3 tests/admin.py    # sudo and the desktop's password window: who may act as root
python3 tests/powercut.py # the power going during writes, and the next start mending the disk
python3 tests/update.py   # update an installed system: what stays, what's new, a power cut halfway
python3 tests/welcome.py  # the ISO's first screen: Try Kite or Install Kite
python3 tests/files.py    # the file explorer: new folder, copy and paste, delete, details, pictures
python3 tests/smp.py      # 4 CPUs: started, counted, and four programs at once in the time of one
python3 tests/download.py # HTTPS, certificates, redirects and checksums, against servers of its own
python3 tests/software.py # pkg get, run, still there after a restart, remove (serves out/software)
python3 tests/software_app.py # Software: Install, Play, and the Apps menu's column for it
```

## Roadmap

Roughly in order; each step is checked by running a real program.

1. **More of Linux for real tools**: hardware watchpoints (debug registers). Threads of one program already run on several
   CPUs (TLB shootdowns); next, finer locks so the kernel itself runs in parallel, and device
   interrupts through the I/O APIC.
2. **More disk**: Software's packages already live on the disk; next, the whole root file system
   on ext2 instead of the boot archive, interrupt-driven I/O, and AHCI for real PCs. And sound.
3. **Run the targets**: fastfetch and git run; next then coreutils as a compatibility test.
4. **More Windows**: BusyBox for Windows runs. Next: more real console programs (7-Zip), then
   windows and graphics.
5. **Games**: real OpenGL and Vulkan run (Mesa's llvmpipe and lavapipe), with 3D games to prove
   it. Next: sound, so games stop running silently.
6. Later: running make/gcc/cmake on the system itself.

## Licenses of what's used

Kite's own code is under the [MIT license](../LICENSE). What it's built on has its own:

- [Limine](https://codeberg.org/Limine/Limine) (BSD-2-Clause) is downloaded at build time. It starts the ISO on computers without UEFI, and its
  boot protocol is the one our own bootloader speaks.
- Rust crates: `limine`, `spin`, `linked_list_allocator` (MIT/Apache-2.0).
- The console font is [Spleen](https://github.com/fcambus/spleen) 8x16 (BSD-2-Clause, `kernel/src/font-LICENSE`),
  converted by `tools/bdf2rs.py`.
- The apps' fonts, downloaded at build time: [Inter](https://rsms.me/inter/) and
  [JetBrains Mono](https://www.jetbrains.com/lp/mono/), both SIL Open Font License (their OFL.txt
  is copied next to them in `/usr/share/fonts`).
- The test programs link against glibc (LGPL) from the build machine.
- [SDL 2](https://libsdl.org/) (zlib license) is downloaded at build time. Chocolate Doom
  (GPL-2.0) and Freedoom (BSD-3-Clause, its copyright file is copied next to the WAD) come from
  the build machine's packages.
- Window titles are drawn in [Inter](https://rsms.me/inter/) (SIL Open Font License,
  `kernel/src/title-font-LICENSE`), pre-rendered into `kernel/src/title-font.bin`.
- Lumen's icons are from the [Papirus](https://github.com/PapirusDevelopmentTeam/papirus-icon-theme) icon theme
  (GPL-3.0, rendered to PNG by `tools/papirus.py` into `rootfs/usr/share/icons/papirus`), with KDE's [Oxygen](https://invent.kde.org/frameworks/oxygen-icons) icon theme
  (LGPL-3.0-or-later; `rootfs/usr/share/icons/oxygen/README` and the license texts beside it).
- Lumen's wallpapers are photos from [Wikimedia Commons](https://commons.wikimedia.org/) under
  CC BY, CC BY-SA and CC0, cropped and scaled; each one's author, license and source page are in
  `rootfs/usr/share/backgrounds/CREDITS.txt`.
