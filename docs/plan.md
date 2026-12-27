# The plan: Kite as a whole operating system

Written December 14, 2026. Everything wanted, in one list: [backlog.md](backlog.md).

**The goal:** a system people can install and use, not a lot of parts. Start the download, click
Install, make your account, restart, and the computer is yours: your files, your apps, your look.
Then Flatpak and Windows apps, and as much customizing as you like.

**The test:** somebody uses Kite for an hour without help and without the command line. They install
it, make an account, write something, browse the web, install an app and restart, and everything is
still there.

## Next (written down December 15, 2026)

1. Commit and push what's here (nothing since 0.2.1 is committed).
2. Rebuild, run the tests, and release a new Kite: 0.2.1 doesn't look for its store on GitHub, so
   there it stays empty.
3. Run the `software` workflow once (it has never run; the packages there now were uploaded from
   the computer Kite was built on).
4. Updates over the network, without an ISO (the end of section 1). Mind the power going while the
   boot partition is rewritten: without an ISO at hand nothing would start the computer.
5. Themes (section 3).
6. ~~The GitHub repository is called Kite now: the website and README still link to its old name.~~
   Done December 26, 2026: they link to github.com/XenoTechWorks/Kite.
7. (December 25, 2026) Firefox runs: Mozilla's ESR, sandboxed, loading pages, with the mouse and
   keyboard (`tests/firefox.py`; details.md, "Firefox"). Next for it is speed: a minute for a page.
   (December 26, 2026: about 3.5 seconds to its first page now, with one program's threads on
   several CPUs, a faster kernel heap and memory filled in as it's touched.)

## 1. Installation (first)

How it is today:

- `install` (`user/src/install.zig`) makes two partitions: the boot one (bootloader, kernel) and
  "Kite system", an ext2 with every file of the system, which the kernel mounts as `/`. Changes
  anywhere on it last.
- The ISO still runs from memory: `initramfs.cpio` (about 96 MB unpacked) goes into the kernel's
  256 MB heap, with home on a disk at `/root` when there is one.
- Accounts, homes and installed apps are where Linux keeps them on an installed system. On the
  ISO they're kept under `/root` and put back by `init` at each start.
- An installed system has one account, the person's, who is its administrator. Root is locked.
- What's still missing for that: Settings can't yet make somebody else an administrator
  (`sudo useradd -G wheel NAME` can), and a forgotten password needs a recovery start.

To do:

- [x] **The system on the disk.** The installer copies every file to one ext2 partition ("Kite
      system"), and the kernel uses it as `/` when the bootloader brings no boot archive
      (`fs::mount_root`). `/proc`, `/sys`, `/dev`, `/run`, `/tmp` and `/boot` stay in memory. The
      ISO goes on running from memory. Done December 14, 2026; `tests/install.py` checks it.
- [x] Accounts, homes and apps in their usual places (`/etc`, `/home`, `/var/lib/software`) on an
      installed system, without the copies under `/root`. (The ISO keeps them under `/root`, the
      part of it that lasts.) Done December 14, 2026.
- [x] **An installer with steps:** welcome, disk, your name and password, time zone, a summary, then
      progress and a Restart button. Say clearly what will be erased. Done December 15, 2026;
      `tests/installer_window.py` goes through it.
- [x] The ISO offers "Try Kite" or "Install Kite" when it starts (the login screen, while there's
      nobody to log in as). Done December 15, 2026; `tests/welcome.py`.
- [x] A first account that isn't root, with a password, and a way to do an administrator's things
      from it: the group `wheel`, `sudo`, and `admin`, which asks in a window (Software and
      Settings use it). Root is locked on an installed system. Done December 15, 2026;
      `tests/admin.py`.
- [x] **Updates** that replace the system and keep files, accounts, apps and changed settings: from a
      newer ISO, in the installer's window or `install --update /dev/vdX`. Done December 15, 2026;
      `tests/update.py`.
- [ ] Updates over the network, without an ISO.
- [x] What happens when the power goes during an install or a write (ext2 has no journal): a disk
      that wasn't unmounted is checked and mended at the next start, a rename replaces a file in
      one write, so nothing saved that way is lost, and an update that was cut short is finished
      by doing it again. Done December 15, 2026; `tests/powercut.py`.
- [x] Tests: install, restart, change something in `/etc`, restart, still there; update, still there.

## 2. Software for everybody

- [x] Packages on a server on the internet: GitHub, as the files of a release called "software".
      Kite downloads them from there over HTTPS and checks them (`tests/download.py`);
      `software/publish.sh` puts them there. Done December 15, 2026.
- [x] Installing without being root: Software asks for the person's password (the store is
      `/var/lib/software`, root's). Done December 15, 2026; `tests/software_app.py`.

## 3. Themes

- [ ] A theme is a folder of files: colors, icons, fonts, window style, panel layout, wallpaper.
- [ ] Desktop Settings lists, previews and switches them; Software has a section for them.
- [ ] A page in `docs/` on making one.

## 4. Flatpak

Needs the system on the disk first: its runtimes are large.

- [x] Run `flatpak` and `bwrap`: mount and user namespaces, bind mounts, `pivot_root` and seccomp
      in the kernel; Software's `flatpak` package; a local app installs and runs (`tests/flatpak.py`).
- [x] D-Bus (a session bus, with dconf and libpeas: Software's `dbus`, `dconf` and `libpeas`).
- [x] A system bus (init starts it; so does installing `dbus`).
- [ ] Sandboxes as strong as Linux's: read-only bind mounts, id maps, and PID and network
      namespaces that keep apart (today they're accepted, but the sandbox shares them).
- [ ] The portals apps ask for files through.
- [ ] Flatpak's apps in the Apps menu (their `.desktop` files are in `~/.local/share/flatpak/exports`).
- [ ] One simple app from Flathub, from install to window.

## 5. Windows apps

- [ ] Wine instead of growing Kite's own Windows layer: it's a Linux program, so what Flatpak needs
      helps it too.
- [ ] Notepad in a window, then one real app, then a game.

## Later

- Real computers: disks (AHCI, NVMe), USB, network cards, more than one monitor. Today there are
  drivers for QEMU's virtual disk, network and sound only.
- Graphics cards: 3D is drawn by the processor, so heavy games are slow.
