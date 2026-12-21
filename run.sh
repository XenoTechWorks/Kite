#!/usr/bin/env bash
# Boots out/kite.iso in QEMU. The screen opens in a QEMU window; the serial log (kernel
# messages + a second terminal) goes to out/serial.log (or this terminal with SERIAL=stdio).
#
#   ./run.sh                     window: the login screen, then the desktop (Lumen), with the home
#                                disk (out/disk.img) as you left it: your files and installed packages
#   ./run.sh --fresh             the same with a brand-new home disk, as on a first boot (thrown
#                                away when QEMU ends; out/disk.img isn't touched)
#   ./run.sh --uefi              the same with UEFI firmware, so Kite's own bootloader starts it (else Limine does)
#   ./run.sh --vscode            screen in a browser tab (VSCodium Simple Browser) via noVNC
#   ./run.sh --text              no window, no desktop: the shell runs right here over the serial port
#   ./run.sh --installed FILE    boot a disk `install` put the system on (UEFI firmware, no ISO)
#   OVMF=FILE ./run.sh --uefi    which UEFI firmware (found by itself on Ubuntu, Arch and Fedora)
#   CPUS=2 ./run.sh              how many CPUs (default 4)
#   MEM=2G ./run.sh              how much RAM (default 1G; games want more)
#   AUDIO=pa ./run.sh            another QEMU sound driver (pipewire is the default; none: silent)
#   MONITOR=2560x1440 ./run.sh   a monitor of that size (1280x800 otherwise)
#   DISPLAY_BACKEND=sdl ./run.sh another QEMU display (gtk is the default; gtk,gl=on also works)
# With out/software built (python3 software/build.py), it also serves that to Software.
set -euo pipefail

root="$(cd "$(dirname "$0")" && pwd)"
arch="${KITE_ARCH:-x86_64}"
# DISPLAY_BACKEND=gtk (default), sdl, or anything QEMU's -display takes:
# DISPLAY_BACKEND=gtk,gl=on ./run.sh
display=(-display "${DISPLAY_BACKEND:-gtk}")
boot=(-cdrom "$root/out/kite.iso")
disk=()
text=0
words=() # for the kernel's command line
# The UEFI firmware for QEMU, where distributions put it.
find_ovmf() {
    local f
    for f in "${OVMF:-}" /usr/share/ovmf/OVMF.fd /usr/share/edk2/x64/OVMF.4m.fd /usr/share/edk2/ovmf/OVMF.stateless.fd; do
        if [[ -n "$f" && -f "$f" ]]; then echo "$f"; return; fi
    done
    echo "No UEFI firmware for QEMU: install ovmf (Ubuntu) or edk2-ovmf (Arch, Fedora), or set OVMF" >&2
    return 1
}
# What to undo when this script ends (servers it started, a fresh disk).
cleanup=()
trap 'for c in "${cleanup[@]}"; do eval "$c"; done' EXIT
if [[ -f "$root/out/disk.img" ]]; then
    disk=(-drive "file=$root/out/disk.img,if=none,id=home,format=raw" -device virtio-blk-pci,drive=home,disable-legacy=on)
fi
while [[ $# -gt 0 ]]; do
    case "$1" in
        --text)
            display=(-display none)
            words+=(text)
            text=1
            shift ;;
        --fresh)
            # Made as build.sh makes out/disk.img (4 GiB, sparse), from the same starting files.
            fresh="$(mktemp "$root/out/fresh-disk-XXXXXX.img")"
            cleanup+=("rm -f '$fresh'")
            mkfs.ext2 -q -F -L home -d "$root/disk" "$fresh" 4096M
            disk=(-drive "file=$fresh,if=none,id=home,format=raw" -device virtio-blk-pci,drive=home,disable-legacy=on)
            echo "A fresh home disk (thrown away afterwards; out/disk.img is kept as it is)"
            shift ;;
        --uefi)
            ovmf="$(find_ovmf)"
            boot+=(-bios "$ovmf")
            shift ;;
        --installed)
            ovmf="$(find_ovmf)"
            boot=(-bios "$ovmf")
            disk=(-drive "file=$2,if=none,id=home,format=raw" -device virtio-blk-pci,drive=home,disable-legacy=on)
            shift 2 ;;
        --vscode)
            # Screen goes to a websocket VNC server; noVNC (out/novnc) shows it in a browser tab,
            # e.g. VSCodium's Simple Browser at http://localhost:6080/vnc.html?autoconnect=1&port=5700
            if [[ ! -f "$root/out/novnc/vnc.html" ]]; then
                echo "noVNC missing: download https://github.com/novnc/noVNC (v1.5.0) into out/novnc" >&2
                exit 1
            fi
            display=(-display none -vnc localhost:0,websocket=5700)
            python3 -m http.server 6080 --bind 127.0.0.1 --directory "$root/out/novnc" >/dev/null 2>&1 &
            web_pid=$!
            cleanup+=("kill $web_pid 2>/dev/null")
            echo "Open in VSCodium (Ctrl+Shift+P > Simple Browser: Show):"
            echo "  http://localhost:6080/vnc.html?autoconnect=1&port=5700&resize=scale"
            shift ;;
        --arch)
            arch="$2"
            shift 2 ;;
        *) break ;;
    esac
done

# aarch64: there is no boot archive yet, so boot the kernel alone from the FAT directory QEMU
# exposes as a disk, through the aarch64 UEFI firmware.
if [[ "$arch" == "aarch64" ]]; then
    firmware="${AARCH64_FIRMWARE:-/usr/share/qemu/edk2-aarch64-code.fd}"
    if [[ ! -f "$firmware" ]]; then
        echo "No aarch64 UEFI firmware at $firmware (set AARCH64_FIRMWARE)" >&2
        exit 1
    fi
    if [[ ! -d "$root/out/arm" ]]; then
        echo "Run: KITE_ARCH=aarch64 ./build.sh" >&2
        exit 1
    fi
    arm_args=()
    for arg in "$@"; do
        if [[ "$arg" != "--text" ]]; then arm_args+=("$arg"); fi
    done
    if (( text )) || [[ "${SERIAL:-file}" == stdio ]]; then
        serial=(-serial stdio)
    else
        serial=(-serial "file:$root/out/serial.log")
        echo "Serial log: $root/out/serial.log"
    fi
    if (( text )); then
        display=(-display none)
    else
        display=(-display "${DISPLAY_BACKEND:-gtk}" -device virtio-gpu-pci)
    fi
    if (( text )); then
        echo "QEMU: aarch64 virt, ${CPUS:-1} CPUs, ${MEM:-1G} RAM, serial only"
    else
        echo "QEMU: aarch64 virt, ${CPUS:-1} CPUs, ${MEM:-1G} RAM, display ${DISPLAY_BACKEND:-gtk}"
    fi
    qemu-system-aarch64 -M virt -cpu max -m "${MEM:-1G}" -smp "${CPUS:-1}" \
        -bios "$firmware" \
        -drive "file=fat:rw:$root/out/arm,format=raw,if=none,id=esp" \
        -device virtio-blk-pci,drive=esp \
        "${serial[@]}" -no-reboot "${display[@]}" "${arm_args[@]}"
    exit
fi
# Software's packages (software/build.py), served where the guest looks for them: port 8086 here,
# which QEMU's user network shows the guest as 10.0.2.2:8086. Stopped again with QEMU.
if [[ -f "$root/out/software/index" ]] && ! (exec 3<>/dev/tcp/127.0.0.1/8086) 2>/dev/null; then
    python3 -m http.server 8086 --bind 127.0.0.1 --directory "$root/out/software" >/dev/null 2>&1 &
    server=$!
    cleanup+=("kill $server 2>/dev/null")
fi
# Without it Software uses Kite's packages on GitHub.
if [[ -f "$root/out/software/index" ]]; then words+=(software=http://10.0.2.2:8086/); fi
if (( ${#words[@]} )); then display+=(-fw_cfg "name=opt/kite/cmdline,string=${words[*]}"); fi
# KVM when this machine lets us use it (much faster: OpenGL and Vulkan are drawn by the
# processor), else QEMU's emulation. On Ubuntu: sudo usermod -aG kvm $USER, then log in again.
# -cpu max works with both: without it QEMU's default qemu64 hides SSE4/AVX from the guest.
if [[ -r /dev/kvm && -w /dev/kvm ]]; then
    accel=(-accel kvm -accel tcg)
    how="KVM"
else
    accel=(-accel tcg)
    how="TCG (no usable /dev/kvm: slow; add yourself to the kvm group)"
fi
# The GUI saves the serial log to a file, so a paused or scrolled terminal can't stall QEMU.
serial=(-serial stdio)
if (( ! text )) && [[ "${SERIAL:-file}" != stdio ]]; then
    serial=(-serial "file:$root/out/serial.log")
    echo "Serial log: $root/out/serial.log"
fi
echo "QEMU: $how, ${CPUS:-4} CPUs, ${MEM:-1G} RAM, display ${DISPLAY_BACKEND:-gtk}"
# Sound: a virtio sound card, played through PipeWire (AUDIO=pa, alsa, ... for another of QEMU's
# audio drivers; AUDIO=none for a silent card).
sound=(-audiodev "${AUDIO:-pipewire},id=snd0" -device virtio-sound-pci,audiodev=snd0)
# The monitor: QEMU's graphics card tells Kite its size, as a real one does.
if [[ -n "${MONITOR:-}" ]]; then
    if [[ ! "$MONITOR" =~ ^([0-9]+)x([0-9]+)$ ]]; then
        echo "MONITOR is a size, like 2560x1440" >&2
        exit 1
    fi
    display+=(-vga none -device "VGA,xres=${BASH_REMATCH[1]},yres=${BASH_REMATCH[2]},vgamem_mb=64")
fi
qemu-system-x86_64 -M q35 "${accel[@]}" -cpu max -m "${MEM:-1G}" -smp "${CPUS:-4}" "${boot[@]}" \
    -device virtio-tablet-pci,disable-legacy=on "${sound[@]}" \
    -netdev user,id=n0 -device virtio-net-pci,netdev=n0,disable-legacy=on \
    "${serial[@]}" "${display[@]}" "${disk[@]}" "$@"
