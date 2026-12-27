#!/usr/bin/env bash
# Builds everything into out/kite.iso. Run inside Linux (WSL Ubuntu 24.04 works).
#
#   ./build.sh          build the kernel, the programs, the boot archive and the ISO
#
# Needs: Rust nightly (rustup), Zig 0.17, Go (for the Go programs; skipped without it), gcc, cpio, xorriso, and Limine's binaries (see README).
set -euo pipefail

root="$(cd "$(dirname "$0")" && pwd)"
out="$root/out"
# The root filesystem is put together on a Linux filesystem: a Windows drive (/mnt/c in WSL) can't
# keep Unix permissions, and every file would end up rwxrwxrwx.
stage="${KITE_STAGE:-$HOME/.cache/kite/root}"
zig="${ZIG:-$HOME/tools/zig-x86_64-linux-0.17.0/zig}"
limine="${LIMINE_DIR:-$HOME/tools/limine}"

step() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }

arch="${KITE_ARCH:-x86_64}"

# aarch64 is a bring-up target for now: the kernel boots and reports what the bootloader gave it,
# but the programs are still x86-64 (and the Windows layer is x86-only), so there is no boot
# archive yet. It boots from a FAT directory QEMU exposes as a disk, not from an ISO.
if [[ "$arch" == "aarch64" ]]; then
    step "kernel (aarch64)"
    (cd "$root/kernel" && cargo build --release --quiet --target aarch64-unknown-none)
    kernel="$root/kernel/target/aarch64-unknown-none/release/kernel"
    arm="$out/arm"
    rm -rf "$arm"
    mkdir -p "$arm/EFI/BOOT" "$arm/boot"
    cp "$kernel" "$arm/boot/kernel"
    cp "$limine/BOOTAA64.EFI" "$arm/EFI/BOOT/"
    cp "$root/limine.aarch64.conf" "$arm/limine.conf"
    step "done: $arm (boot with: ./run.sh --arch aarch64)"
    exit 0
fi

step "kernel"
(cd "$root/kernel" && cargo build --release --quiet)
kernel="$root/kernel/target/x86_64-unknown-none/release/kernel"

step "programs"
rm -rf "$stage"
mkdir -p "$stage/bin" "$stage/sbin" "$stage/root" "$stage/tmp" "$out"  # (git keeps no empty folders)
cp -r "$root/rootfs/." "$stage/"
find "$stage" -type d -exec chmod 755 {} +
find "$stage" -type f -exec chmod 644 {} +
# /usr/bin and /usr/sbin are /bin and /sbin, as on today's Linux distributions ("merged /usr"),
# so programs that start others by their full path find them (scp runs /usr/bin/ssh).
mkdir -p "$stage/usr"
ln -s ../bin "$stage/usr/bin"
ln -s ../sbin "$stage/usr/sbin"
for program in init fresh ls cat echo uname fileops glance clock textclock widgets calc files edit textedit eyes gzip tar zip pkg users ping ifconfig host nc doom terminal greeter lumen power install admin pictures software sysmon settings desktop-settings play head tail printf; do
    dest="$stage/bin/$program"
    [[ $program == init ]] && dest="$stage/sbin/init"
    # Most are built small; what unpacks packages is built fast (a third quicker at gzip).
    mode="${ZIG_MODE:-ReleaseSmall}"
    [[ $program == pkg || $program == gzip || $program == tar ]] && mode="${ZIG_MODE:-ReleaseFast}"
    "$zig" build-exe "$root/user/src/$program.zig" -target x86_64-linux-none -O $mode -fstrip \
        -fsingle-threaded --name "$program" -femit-bin="$dest" --cache-dir "$root/user/.zig-cache" \
        --global-cache-dir "$HOME/.cache/zig"
done
for name in mkdir rm touch cp chmod clear; do ln -sf fileops "$stage/bin/$name"; done
for name in gunzip zcat; do ln -sf gzip "$stage/bin/$name"; done
ln -sf zip "$stage/bin/unzip"
for name in id whoami su sudo login useradd passwd; do ln -sf users "$stage/bin/$name"; done
for name in reboot poweroff shutdown; do ln -sf power "$stage/bin/$name"; done
chmod 600 "$stage/etc/shadow"
ln -sf fresh "$stage/bin/sh"
ln -sf fresh "$stage/bin/kpsh"  # its name until December 2026: scripts of games already on people's disks start with it

step "Go programs (the panel, Polaris, claude-chat, sketch)"
if command -v go >/dev/null; then
    for program in panel sketch polaris claude-chat agents; do
        (cd "$root/go" && CGO_ENABLED=0 go build -mod=vendor -p 2 -trimpath -ldflags="-s -w" -o "$stage/bin/$program" "./cmd/$program")
    done
else
    echo "    no Go here: skipping the panel, Polaris, claude-chat and sketch (Lumen runs without a panel)"
fi

step "Linux test programs (built with gcc, copied in unchanged)"
gcc -O2 -static -o "$stage/bin/hello-static" "$root/tests/hello.c"
gcc -O2 -o "$stage/bin/hello-dynamic" "$root/tests/hello.c"
# Copies a Linux program from this machine, unchanged, with the shared libraries it needs.
add_host_program() {
    local program="$1"
    [[ "$(dirname "$program")" == "$stage/bin" ]] || cp -L "$program" "$stage/bin/"
    ldd "$program" | grep -o '/[^ ]*' | while read -r lib; do
        mkdir -p "$stage$(dirname "$lib")"
        cp -L "$lib" "$stage$lib"
    done
}
add_host_program "$stage/bin/hello-dynamic"
# The C library's other parts, which programs installed later (pkg install, agents install)
# expect to find, whether or not anything copied in here needs them. `pkg install` treats Ubuntu's
# libc6 as already here, so every library libc6 ships has to be (libmvec: chocolate-doom).
for lib in libm.so.6 libmvec.so.1 libpthread.so.0 libdl.so.2 librt.so.1 libresolv.so.2 libanl.so.1 \
           libutil.so.1 libnsl.so.1 libBrokenLocale.so.1 libc_malloc_debug.so.0 libnss_files.so.2 \
           libnss_dns.so.2 libthread_db.so.1 libgcc_s.so.1 libstdc++.so.6; do
    for dir in /usr/lib /lib/x86_64-linux-gnu /usr/lib/x86_64-linux-gnu /usr/lib64; do
        if [[ -e "$dir/$lib" ]]; then
            mkdir -p "$stage$dir"
            cp -L "$dir/$lib" "$stage$dir/"
            break
        fi
    done
done
gcc -O2 -o "$stage/bin/signal-test" "$root/tests/signals.c"
gcc -O2 -pthread -o "$stage/bin/thread-test" "$root/tests/threads.c"
gcc -O2 -o "$stage/bin/anonmem-test" "$root/tests/anonmem.c"
gcc -O2 -Wno-unused-result -o "$stage/bin/cow-test" "$root/tests/cow.c"
gcc -O2 -pthread -Wno-unused-result -o "$stage/bin/pagerace" "$root/tests/pagerace.c"
gcc -O2 -Wno-unused-result -o "$stage/bin/events-test" "$root/tests/events.c"
gcc -O2 -Wno-unused-result -o "$stage/bin/pty-test" "$root/tests/ptys.c"
gcc -O2 -Wno-unused-result -o "$stage/bin/jail-test" "$root/tests/jail.c"
gcc -O2 -static -Wno-unused-result -o "$stage/bin/sandbox-test" "$root/tests/sandbox.c"
gcc -O2 -Wno-unused-result -o "$stage/bin/trace-test" "$root/tests/trace.c"
gcc -O2 -Wno-unused-result -o "$stage/bin/memfd-test" "$root/tests/memfd.c"
gcc -O2 -Wno-unused-result -o "$stage/bin/stress-test" "$root/tests/stress.c"
gcc -O2 -Wno-unused-result -o "$stage/bin/edges-test" "$root/tests/edges.c"
gcc -O2 -static -o "$stage/bin/spin" "$root/tests/spin.c"

step "Windows layer (winload) and Windows test programs"
g++ -std=c++20 -O2 -static -fno-exceptions -fno-rtti -Wall -Wextra -o "$stage/bin/winload" "$root"/windows/src/*.cpp
# The Windows test programs need mingw-w64 (Void: cross-x86_64-w64-mingw32; Ubuntu:
# mingw-w64). Without it they're left out, and the rest builds.
if command -v x86_64-w64-mingw32-gcc >/dev/null; then
    # Each test twice: against msvcrt.dll (mingw's default) and against the UCRT (ucrtbase.dll, what
    # Visual Studio uses). This GCC has no -mcrtdll, so a specs file swaps the runtime library.
    ucrt_specs="$HOME/.cache/kite/ucrt.specs"
    mkdir -p "$(dirname "$ucrt_specs")"
    x86_64-w64-mingw32-gcc -dumpspecs | sed 's/-lmsvcrt/-lucrt/g' > "$ucrt_specs"
    for program in hello winapi files threads; do
        x86_64-w64-mingw32-gcc -O2 -o "$stage/bin/$program.exe" "$root/tests/windows/$program.c"
        x86_64-w64-mingw32-gcc -O2 -specs="$ucrt_specs" -D_UCRT -o "$stage/bin/$program-ucrt.exe" "$root/tests/windows/$program.c"
    done
    # A DLL and a program that uses it (linked, and through LoadLibrary).
    x86_64-w64-mingw32-gcc -O2 -shared -o "$stage/bin/mathlib.dll" -Wl,--out-implib,"$out/libmathlib.a" "$root/tests/windows/mathlib.c"
    x86_64-w64-mingw32-gcc -O2 -o "$stage/bin/dlltest.exe" "$root/tests/windows/dlltest.c" -L"$out" -lmathlib
    # C++ (iostream, containers, exceptions): once with the C++ runtime built in, once using mingw's own
    # libstdc++-6.dll and libgcc_s_seh-1.dll, copied in unchanged.
    x86_64-w64-mingw32-g++ -O2 -static-libgcc -static-libstdc++ -o "$stage/bin/cpp.exe" "$root/tests/windows/cpp.cpp"
    x86_64-w64-mingw32-g++ -O2 -o "$stage/bin/cpp-dll.exe" "$root/tests/windows/cpp.cpp"
    mingw_dlls="$(dirname "$(x86_64-w64-mingw32-g++ -print-file-name=libstdc++-6.dll)")"
    # (Arch keeps them apart from the compiler, and its C++ runtime uses winpthreads too.)
    [[ -f "$mingw_dlls/libgcc_s_seh-1.dll" ]] || mingw_dlls="$(x86_64-w64-mingw32-gcc -print-sysroot)/bin"
    [[ -f "$mingw_dlls/libgcc_s_seh-1.dll" ]] || mingw_dlls=/usr/x86_64-w64-mingw32/bin
    [[ ! -f "$mingw_dlls/libwinpthread-1.dll" ]] || cp "$mingw_dlls/libwinpthread-1.dll" "$stage/bin/"
    cp "$mingw_dlls/libstdc++-6.dll" "$mingw_dlls/libgcc_s_seh-1.dll" "$stage/bin/"

else
    echo "    no mingw-w64 here: skipping the Windows test programs"
fi

# Real Windows programs downloaded as they are (see docs/details.md: "Real Windows programs").
winapps="${WINAPPS:-$HOME/src/winapps}"
for app in busybox64.exe 7za.exe; do
    [[ -f "$winapps/$app" ]] && install -m 755 "$winapps/$app" "$stage/bin/$app"
done

# Unmodified Linux programs built from their own sources (see docs/details.md: "Real Linux programs").
# git straight from Ubuntu, with the template files `git init` copies.
step "git (/usr/bin/git)"
add_host_program /usr/bin/git
mkdir -p "$stage/usr/share/git-core"
cp -r /usr/share/git-core/templates "$stage/usr/share/git-core/"
# Its https:// (and http://) remotes: helper programs git runs from its exec path.
git_exec="$(git --exec-path)"
if [[ -x "$git_exec/git-remote-http" ]]; then
    mkdir -p "$stage$git_exec"
    cp -L "$git_exec/git-remote-http" "$stage$git_exec/"
    for name in git-remote-https git-remote-ftp git-remote-ftps; do ln -sf git-remote-http "$stage$git_exec/$name"; done
    ldd "$git_exec/git-remote-http" | grep -o '/[^ ]*' | while read -r lib; do
        mkdir -p "$stage$(dirname "$lib")"
        cp -L "$lib" "$stage$lib"
    done
fi

# curl straight from Ubuntu too: HTTP over our TCP, HTTPS through its own OpenSSL.
if [[ -x /usr/bin/curl ]]; then
    step "curl (/usr/bin/curl)"
    add_host_program /usr/bin/curl
fi

# OpenSSH's client side from Ubuntu: ssh and scp, key making, and the agent that keeps keys
# (it talks over a Unix socket).
if [[ -x /usr/bin/ssh ]]; then
    step "OpenSSH client (/usr/bin/ssh)"
    for program in ssh scp ssh-keygen ssh-agent ssh-add; do
        add_host_program "/usr/bin/$program"
    done
fi

# OpenSSH's server from Ubuntu, so this machine can be logged in to. If the build machine has no
# sshd, the openssh-server package (and libwrap, the one library it adds) is downloaded and
# unpacked into the cache, not installed. Its unprivileged half is shut away in /run/sshd.
step "OpenSSH server (sshd)"
sshd_bin=/usr/sbin/sshd
if [[ ! -x "$sshd_bin" ]]; then
    sshd_cache="$HOME/.cache/kite/sshd"
    if [[ ! -x "$sshd_cache/root/usr/sbin/sshd" || ! -e "$sshd_cache/root/usr/lib/x86_64-linux-gnu/libwrap.so.0" ]]; then
        mkdir -p "$sshd_cache"
        (cd "$sshd_cache" && apt-get download openssh-server libwrap0 >/dev/null)
        for deb in "$sshd_cache"/*.deb; do dpkg-deb -x "$deb" "$sshd_cache/root"; done
    fi
    sshd_bin="$sshd_cache/root/usr/sbin/sshd"
    cp -L "$sshd_cache"/root/usr/lib/x86_64-linux-gnu/libwrap.so.0 "$stage/lib/x86_64-linux-gnu/"
fi
add_host_program "$sshd_bin"
mv "$stage/bin/sshd" "$stage/sbin/sshd"
mkdir -p "$stage/run/sshd" "$stage/var/log"
chmod 755 "$stage/run/sshd" "$stage/var/log"

# strace, from Ubuntu: it watches another program's system calls through ptrace.
if [[ -x /usr/bin/strace ]]; then
    step "strace (/usr/bin/strace)"
    add_host_program /usr/bin/strace
fi

# Programs that run others in a pseudo-terminal: script (records a session) and tmux. With them,
# the terminfo entries that tell full-screen programs how to drive the console (linux) and the
# terminals they may find themselves in.
step "script and tmux, and terminfo"
for program in script tmux; do
    [[ -x "/usr/bin/$program" ]] && add_host_program "/usr/bin/$program"
done
# glibc's C.UTF-8 locale (the shell starts with LANG=C.UTF-8): tmux won't run without UTF-8.
if [[ -d /usr/lib/locale/C.utf8 ]]; then
    mkdir -p "$stage/usr/lib/locale"
    cp -r /usr/lib/locale/C.utf8 "$stage/usr/lib/locale/"
fi
for entry in d/dumb l/linux v/vt100 v/vt220 x/xterm x/xterm-256color s/screen s/screen-256color t/tmux t/tmux-256color; do
    [[ -e "/usr/share/terminfo/$entry" ]] && install -D -m 644 "/usr/share/terminfo/$entry" "$stage/usr/share/terminfo/$entry"
done

# Anything else you want to try, by name or path, as in:
#     EXTRA_PROGRAMS="jq bc sed" ./build.sh
# Each is copied in with the shared libraries it needs. A good way to find out whether a program
# runs here: if it does, nothing about it was changed to make it.
for extra in ${EXTRA_PROGRAMS:-}; do
    found="$(command -v "$extra" 2>/dev/null || true)"
    if [[ -n "$found" ]]; then
        step "$extra ($found)"
        add_host_program "$(readlink -f "$found")"
    else
        echo "  (no $extra on this machine, skipping)"
    fi
done

# Python's standard library, for python3 and for gdb (which has Python inside): everything but
# the test suite, which is a third of it and of no use here.
add_python_stdlib() {
    local py_lib
    py_lib="$(python3 -c 'import sysconfig; print(sysconfig.get_paths()["stdlib"])')"
    [[ -d "$stage$py_lib" ]] && return
    mkdir -p "$stage$(dirname "$py_lib")"
    rsync -a --exclude 'test' --exclude 'idlelib' --exclude '__pycache__' "$py_lib/" "$stage$py_lib/" 2>/dev/null ||
        cp -r "$py_lib" "$stage$(dirname "$py_lib")/"
}

# Python needs its standard library beside the binary, so it gets a step of its own. It adds
# about 30 MiB to the image, so ask for it:  WITH_PYTHON=1 ./build.sh
if [[ -n "${WITH_PYTHON:-}" ]] && command -v python3 >/dev/null; then
    py_bin="$(readlink -f "$(command -v python3)")"
    step "python3 ($py_bin)"
    add_host_program "$py_bin"
    ln -sf "$(basename "$py_bin")" "$stage/bin/python3"
    add_python_stdlib
fi

# gdb, from Ubuntu: a debugger, over ptrace. It has Python inside, so it brings Python's standard
# library too, which makes it big; ask for it:  WITH_GDB=1 ./build.sh
# If the build machine has no gdb, the gdb package and the libraries it adds are downloaded and
# unpacked into the cache (nothing is installed), and copied in from there to where they'd normally be.
if [[ -n "${WITH_GDB:-}" ]]; then
    step "gdb"
    gdb_root=""
    if [[ ! -x /usr/bin/gdb ]]; then
        gdb_cache="$HOME/.cache/kite/gdb"
        if [[ ! -x "$gdb_cache/root/usr/bin/gdb" || ! -e "$gdb_cache/root/usr/lib/x86_64-linux-gnu/libipt.so.2" ]]; then
            mkdir -p "$gdb_cache"
            (cd "$gdb_cache" && apt-get download gdb libbabeltrace1 libdebuginfod1t64 libipt2 libsource-highlight4t64 >/dev/null)
            for deb in "$gdb_cache"/*.deb; do dpkg-deb -x "$deb" "$gdb_cache/root"; done
        fi
        gdb_root="$gdb_cache/root"
    fi
    cp -L "$gdb_root/usr/bin/gdb" "$stage/bin/"
    LD_LIBRARY_PATH="$gdb_root/usr/lib/x86_64-linux-gnu" ldd "$gdb_root/usr/bin/gdb" | grep -o '/[^ ]*' | while read -r lib; do
        dest="${lib#"$gdb_root"}"
        mkdir -p "$stage$(dirname "$dest")"
        cp -L "$lib" "$stage$dest"
    done
    cp -r "$gdb_root/usr/share/gdb" "$stage/usr/share/"
    # glibc's helper for debuggers to see a program's threads.
    # (Debian keeps it in /lib/x86_64-linux-gnu, Arch in /usr/lib.)
    for thread_db in /lib/x86_64-linux-gnu/libthread_db.so.1 /usr/lib/libthread_db.so.1; do
        if [[ -f $thread_db ]]; then mkdir -p "$stage/lib/x86_64-linux-gnu"; cp -L "$thread_db" "$stage/lib/x86_64-linux-gnu/"; break; fi
    done
    add_python_stdlib
fi

fastfetch="${FASTFETCH:-$HOME/src/fastfetch/build/fastfetch}"
if [[ -x "$fastfetch" ]]; then
    step "fastfetch ($fastfetch)"
    add_host_program "$fastfetch"
fi

# Our SDL 2 (sdl2/), which draws on /dev/window: always there, so SDL programs from Ubuntu
# (`pkg install chocolate-doom`) find it, in both places a program's loader looks, before
# Ubuntu's own SDL could be linked in.
if command -v cmake >/dev/null; then
    step "SDL 2 for /dev/window"
    sdl_out="$(mktemp -d)"
    bash "$root/sdl2/build.sh" "$sdl_out"
    for dir in /lib/x86_64-linux-gnu /usr/lib; do
        mkdir -p "$stage$dir"
        cp -L "$sdl_out/libSDL2-2.0.so.0" "$stage$dir/"
    done
    rm -rf "$sdl_out"
fi

# Chocolate Doom, straight from Ubuntu (apt install chocolate-doom freedoom), drawing through
# our own build of SDL 2 (sdl2/), which puts its windows on /dev/window. Its libraries are worked
# out with ours in place, so none of Ubuntu's SDL's X11 and Wayland ones come along.
if [[ -x /usr/games/chocolate-doom && -f /usr/share/games/doom/freedoom1.wad ]]; then
    step "Chocolate Doom (/usr/games/chocolate-doom), with SDL 2 for /dev/window"
    sdl="$(mktemp -d)"
    bash "$root/sdl2/build.sh" "$sdl"
    cp -L /usr/games/chocolate-doom "$stage/bin/"
    LD_LIBRARY_PATH="$sdl" ldd /usr/games/chocolate-doom | grep -o '/[^ ]*' | while read -r lib; do
        dest="$lib"
        [[ "$lib" == "$sdl"/* ]] && dest="/lib/x86_64-linux-gnu/$(basename "$lib")"
        mkdir -p "$stage$(dirname "$dest")"
        cp -L "$lib" "$stage$dest"
    done
    rm -rf "$sdl"
    # Freedoom: free game data in Doom's format (BSD license), so there's something to play.
    mkdir -p "$stage/usr/share/games/doom" "$stage/usr/share/doc/freedoom"
    cp /usr/share/games/doom/freedoom1.wad "$stage/usr/share/games/doom/"
    cp /usr/share/doc/freedoom/copyright "$stage/usr/share/doc/freedoom/"
fi

step "a sample package"
# A real .deb, built by dpkg-deb, for `pkg install` to chew on. Debian's tools default to zstd
# these days, which we don't unpack, so this one is made with gzip (dpkg reads it either way).
if command -v dpkg-deb >/dev/null; then
    pkgdir="$(mktemp -d)"
    mkdir -p "$pkgdir/DEBIAN" "$pkgdir/usr/bin" "$pkgdir/usr/share/doc/hello"
    cat > "$pkgdir/DEBIAN/control" <<'CONTROL'
Package: hello
Version: 1.0
Architecture: all
Maintainer: Kite
Description: a sample package, to try `pkg install` with
CONTROL
    printf '#!/bin/fresh\necho "Hello from a package!"\n' > "$pkgdir/usr/bin/hello"
    echo "Installed by pkg(1)." > "$pkgdir/usr/share/doc/hello/README"
    chmod 755 "$pkgdir/usr/bin/hello"
    mkdir -p "$stage/usr/share/examples"
    dpkg-deb --build -Zgzip "$pkgdir" "$stage/usr/share/examples/hello_1.0_all.deb" >/dev/null
    rm -rf "$pkgdir"
fi

step "certificates"
# The certificate authorities HTTPS checks servers against (what curl and OpenSSL look for).
if [[ -f /etc/ssl/certs/ca-certificates.crt ]]; then
    mkdir -p "$stage/etc/ssl/certs"
    cp /etc/ssl/certs/ca-certificates.crt "$stage/etc/ssl/certs/"
fi

step "time zones"
# The tz database, as zic compiled it on this machine: /etc/localtime points into it (the installer
# sets it), and zone1970.tab lists the zones to choose from. Each file is copied on its own (no
# hard or symbolic links: the boot archive's reader and the installer make plain files), without
# the posix/ and right/ copies of the whole tree.
if [[ -f /usr/share/zoneinfo/zone1970.tab ]]; then
    mkdir -p "$stage/usr/share/zoneinfo"
    (cd /usr/share/zoneinfo && find . -mindepth 1 -maxdepth 1 ! -name posix ! -name right ! -name posixrules \
        -exec cp -rL {} "$stage/usr/share/zoneinfo/" \;)
else
    echo "    no /usr/share/zoneinfo here: Kite will only know UTC"
fi

step "fonts"
# Inter (SIL Open Font License) for graphical apps, downloaded once.
fonts="$HOME/.cache/kite/fonts"
mkdir -p "$fonts" "$stage/usr/share/fonts"
if [[ ! -s "$fonts/Inter.ttf" ]]; then
    curl -sSLf -o "$fonts/Inter.ttf" "https://github.com/google/fonts/raw/main/ofl/inter/Inter%5Bopsz%2Cwght%5D.ttf"
    curl -sSLf -o "$fonts/Inter-OFL.txt" "https://github.com/google/fonts/raw/main/ofl/inter/OFL.txt"
fi
# JetBrains Mono (SIL Open Font License) for the editors and other monospaced text.
if [[ ! -s "$fonts/JetBrainsMono.ttf" ]]; then
    curl -sSLf -o "$fonts/JetBrainsMono.ttf" "https://github.com/google/fonts/raw/main/ofl/jetbrainsmono/JetBrainsMono%5Bwght%5D.ttf"
    curl -sSLf -o "$fonts/JetBrainsMono-OFL.txt" "https://github.com/google/fonts/raw/main/ofl/jetbrainsmono/OFL.txt"
fi
cp "$fonts"/Inter.ttf "$fonts"/Inter-OFL.txt "$fonts"/JetBrainsMono.ttf "$fonts"/JetBrainsMono-OFL.txt "$stage/usr/share/fonts/"
step "Kite's bootloader (boot/)"
# The UEFI program that starts Kite: on the ISO, and here for the installer to put on the disks it
# sets up. Computers without UEFI start the ISO with Limine.
loader="$out/BOOTX64.EFI"
"$zig" build-exe --dep title-font --dep menu-font --dep splash-font --dep mark -target x86_64-uefi -O ReleaseSafe -fstrip \
    -Mroot="$root/boot/main.zig" -Mtitle-font="$root/kernel/src/title-font.bin" \
    -Mmenu-font="$root/boot/menu-font.bin" -Msplash-font="$root/kernel/src/splash-font.bin" \
    -Mmark="$root/kernel/src/kite.bin" \
    --name BOOTX64 -femit-bin="$loader" --cache-dir "$root/user/.zig-cache" --global-cache-dir "$HOME/.cache/zig"
# Kite's apps as .desktop files, so other desktops' menus (Budgie's) list them as Lumen's panel
# does (go/cmd/panel: its catalog), with the icon it shows (Papirus, else Oxygen).
apps="$stage/usr/share/applications"
rm -rf "$apps"
mkdir -p "$apps"
while IFS='|' read -r program title icon category; do
    picture="/usr/share/icons/papirus/64x64/$icon.png"
    [[ -f "$stage$picture" ]] || picture="/usr/share/icons/oxygen/64x64/$icon.png"
    printf '[Desktop Entry]\nType=Application\nName=%s\nExec=/bin/%s\nIcon=%s\nTerminal=false\nCategories=%s;\n' \
        "$title" "$program" "$picture" "$category" > "$apps/kite-$program.desktop"
done <<'APPS'
terminal|Terminal|utilities-terminal|System
files|Files|system-file-manager|System
textedit|Text Editor|accessories-text-editor|Utility
calc|Calculator|accessories-calculator|Utility
clock|Clock|clock|Utility
polaris|Polaris|internet-web-browser|Network
sketch|Sketch|applications-graphics|Graphics
software|Software|system-software-install|System
sysmon|System Monitor|utilities-system-monitor|System
settings|Settings|preferences-system|Settings
desktop-settings|Desktop Settings|preferences-desktop|Settings
install|Install Kite|drive-harddisk|System
APPS
mkdir -p "$stage/usr/share/kite"
cp "$loader" "$stage/usr/share/kite/BOOTX64.EFI"
chmod 644 "$stage/usr/share/kite/BOOTX64.EFI"
# The little disk image firmware starts a CD from (user/src/mkesp.zig).
"$zig" build-exe "$root/user/src/mkesp.zig" -target x86_64-linux-none -O ReleaseSmall -fstrip -fsingle-threaded \
    --name mkesp -femit-bin="$out/mkesp" --cache-dir "$root/user/.zig-cache" --global-cache-dir "$HOME/.cache/zig"
"$out/mkesp" "$loader" "$out/efi.img"

step "boot archive"
rm -f "$out/initramfs.cpio"
chmod 755 "$stage"/bin/* "$stage"/sbin/*
# su, login and passwd read /etc/shadow, which only root may: set-user-id lets them (after the
# blanket chmod above, which would wipe the bit).
chmod 4755 "$stage/bin/users"
chmod 700 "$stage/root"
chmod 1777 "$stage/tmp" 2>/dev/null || true
(cd "$stage" && find . -mindepth 1 | LC_ALL=C sort | cpio --quiet -o -H newc -R 0:0 > "$out/initramfs.cpio")

step "disk"
# The disk keeps what's saved in /root between boots, so it's only made when missing
# (delete out/disk.img to start over).
# 4 GiB (a sparse file: it takes room only as it fills): Software's games, OpenGL/Vulkan (Mesa,
# with LLVM), Ubuntu's packages (pkg install) and the coding agents (agents install) are kept
# there. A smaller disk from before is grown, its files kept (a copy of it is left as
# out/disk-before-grow.img first).
disk_size=4096
if [[ ! -f "$out/disk.img" ]]; then
    mkfs.ext2 -q -L home -d "$root/disk" "$out/disk.img" ${disk_size}M
    echo "    made out/disk.img (4 GiB ext2)"
elif (( $(stat -c %s "$out/disk.img") < disk_size * 1024 * 1024 )); then
    [[ -f "$out/disk-before-grow.img" ]] || cp "$out/disk.img" "$out/disk-before-grow.img"
    e2fsck -fy "$out/disk.img" >/dev/null 2>&1 || true
    truncate -s ${disk_size}M "$out/disk.img"
    resize2fs -f "$out/disk.img" >/dev/null 2>&1 && echo "    grew out/disk.img to 4 GiB (the old one is out/disk-before-grow.img)"
fi

step "ISO"
iso="$out/iso"
rm -rf "$iso"
mkdir -p "$iso/boot/limine" "$iso/EFI/BOOT"
cp "$kernel" "$iso/boot/kernel"
cp "$out/initramfs.cpio" "$iso/boot/initramfs.cpio"
cp "$root/limine.conf" "$limine/limine-bios.sys" "$limine/limine-bios-cd.bin" "$iso/boot/limine/"
cp "$root/boot/limine-wallpaper.jpg" "$iso/boot/limine/wallpaper.jpg"
cp "$out/efi.img" "$iso/boot/efi.img"
cp "$loader" "$iso/EFI/BOOT/"
xorriso -as mkisofs -quiet -R -r -J -b boot/limine/limine-bios-cd.bin -no-emul-boot -boot-load-size 4 \
    -boot-info-table -hfsplus -apm-block-size 2048 --efi-boot boot/efi.img \
    -efi-boot-part --efi-boot-image --protective-msdos-label "$iso" -o "$out/kite.iso.new" 2>/dev/null
"$limine/limine" bios-install "$out/kite.iso.new" 2>/dev/null
# Moved into place in one step: a Kite already running from the old one keeps reading that.
mv -f "$out/kite.iso.new" "$out/kite.iso"

step "Software's packages (out/software)"
# Games and apps for Software to install, made from Ubuntu's packages (see software/packages.toml).
# Not part of the ISO: run.sh serves them. SKIP_SOFTWARE=1 leaves them as they are.
# Off Ubuntu (no apt-get), they're built in an Ubuntu container, with podman or without.
software_build=()
if command -v apt-get >/dev/null; then
    software_build=(python3 "$root/software/build.py")
elif command -v podman >/dev/null || unshare --user --map-root-user --map-auto true 2>/dev/null; then
    software_build=(bash "$root/software/build-in-container.sh")
fi
if [[ -z "${SKIP_SOFTWARE:-}" && ${#software_build[@]} -gt 0 ]]; then
    if KITE_STAGE="$stage" "${software_build[@]}" > "$out/software.log" 2>&1; then
        grep -v '^    [a-z0-9-]*$' "$out/software.log" || true
    else
        echo "    couldn't build them (see out/software.log); the old ones in out/software are kept"
    fi
elif [[ -z "${SKIP_SOFTWARE:-}" ]]; then
    echo "    no apt-get, podman or user namespaces here: out/software is left as it was"
fi
# Packages leave out the libraries the system had when they were built. If this system no longer
# has one, every package that needs it fails with "error while loading shared libraries".
if [[ -f "$out/software/system-libs" ]]; then
    gone=()
    while read -r lib; do
        found=
        for d in lib/x86_64-linux-gnu usr/lib/x86_64-linux-gnu lib64 lib usr/lib; do
            [[ -e "$stage/$d/$lib" || -L "$stage/$d/$lib" ]] && { found=1; break; }
        done
        [[ -n "$found" ]] || gone+=("$lib")
    done < "$out/software/system-libs"
    if [[ ${#gone[@]} -gt 0 ]]; then
        printf '\033[1;33m    warning:\033[0m out/software was built for a system that had %s, which this one does not:\n' "${#gone[@]} libraries"
        printf '      %s\n' "${gone[@]}"
        echo "    build them again (software/build-in-container.sh) or those games won't start"
    fi
elif [[ -d "$out/software" ]]; then
    echo "    out/software predates its system-libs list: build it again to be sure it matches this system"
fi

step "done: $out/kite.iso ($(du -h "$out/kite.iso" | cut -f1))"
