# Kite

<img src="kernel/src/kite.svg" alt="" width="96" align="right">

**Kite is a hobby operating system, written from scratch, that runs real Linux programs.**

It has its own kernel, its own bootloader and its own desktop, and nothing in it is a Linux
distribution in disguise. But its kernel speaks the same language Linux does, so ordinary Linux
programs like `git` run on it unchanged, and a few Windows ones do too.

![Kite's desktop, with a terminal open](website/images/lumen.jpg)

| Starting up | Logging in |
|---|---|
| ![The boot menu](website/images/bootloader.jpg) | ![The login screen](website/images/login.jpg) |

## What's in it

- **Lumen**, the desktop: a panel, a terminal, files, a text editor, a web browser, settings and more
- **A login screen**, with an account, a home folder and a password for each person
- **A store** with games and apps, from NetHack to Neverball in 3D (for now its games come from the
  computer you build Kite on: see [Software](docs/details.md#software-games-and-apps))
- **Its own tools**: `fresh`, the shell (a *fre*estanding *sh*ell), and `glance`, your system at a glance
- **An installer**, to put Kite on a disk of its own

## Try it

Kite runs in [QEMU](https://www.qemu.org), a virtual computer in a window, so it can't hurt the one
you're using.

**The quick way:** download `kite.iso` from the
[releases page](https://github.com/XenoTechWorks/KernelProject2/releases) and start it:

```sh
qemu-system-x86_64 -M q35 -m 2G -smp 4 -accel kvm -cpu max -cdrom kite.iso \
    -device virtio-tablet-pci -nic user,model=virtio-net-pci
```

(Without KVM, leave out `-accel kvm`. It still works, only slower.)

At the login screen, press **Log In**: there's no password until you set one in Settings. Then have
a look in the **Apps** menu at the top left. Started this way there's no disk, so nothing you save is
kept. Building it yourself gives you one.

**Building it yourself**, on Linux:

1. Install the tools. On Arch:

   ```sh
   sudo pacman -S rustup go qemu-desktop edk2-ovmf libisoburn cpio gcc cmake mingw-w64-gcc
   ```

   On Ubuntu:

   ```sh
   sudo apt install qemu-system-x86 ovmf xorriso cpio gcc g++ cmake golang gcc-mingw-w64-x86-64
   ```

   (Ubuntu also needs Rust from [rustup.rs](https://rustup.rs).)

2. Add nightly Rust, and [Zig 0.17](https://ziglang.org/download/) unpacked as
   `~/tools/zig-x86_64-linux-0.17.0`, and Limine:

   ```sh
   rustup toolchain install nightly --component rust-src --target x86_64-unknown-none
   git clone --depth=1 --branch=v11.2.1-binary https://codeberg.org/Limine/Limine.git ~/tools/limine
   make -C ~/tools/limine
   ```

3. Build it and start it:

   ```sh
   git clone https://github.com/XenoTechWorks/KernelProject2.git kite
   cd kite
   ./build.sh
   ./run.sh --uefi
   ```

## Good to know

- Kite is young, and made for fun and for learning. Don't keep anything on it you can't lose.
- It's been tested in QEMU, not on real computers. If you try one anyway, switch Secure Boot off, and
  mind that **Install Kite erases the whole disk** you pick.
- Kite used to be called KernelProject2, which is why this page's address still says so.

## Finding your way around

| Folder | What's there |
|---|---|
| `boot/` | the bootloader (Zig) |
| `kernel/` | the kernel (Rust) |
| `user/` | the desktop, the shell and the apps (Zig) |
| `go/` | the panel, the browser and other apps (Go) |
| `windows/` | what runs Windows programs (C++) |
| `tests/` | the tests, which start Kite and use it like a person would |

Curious how it all works? **[Kite in detail](docs/details.md)** goes through every part, with the
[roadmap](docs/details.md#roadmap) and the
[licenses](docs/details.md#licenses-of-whats-used) of everything Kite is built on.

## License

Kite's own code is under the [MIT license](LICENSE): use it, change it and share it, as long as you
keep the notice. The icons, wallpapers, fonts and programs by other people that come with it keep
[their own licenses](docs/details.md#licenses-of-whats-used).
