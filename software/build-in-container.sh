#!/usr/bin/env bash
# Builds Software's packages (out/software) inside an Ubuntu 24.04 container, for build machines
# that aren't Ubuntu (software/build.py needs apt-get, apt-cache and dpkg-deb, and works out what
# to bundle with Ubuntu's own libraries). build.sh runs this when there's no apt-get, and
# .github/workflows/software.yml to make the packages everybody gets.
#
#     software/build-in-container.sh        (after build.sh has staged the root)
#
# With podman it's Ubuntu's container image. Without, Ubuntu's "base" system is unpacked into
# ~/.cache/kite/ubuntu-root and entered with unshare and chroot, as an ordinary user: that takes
# a range of user IDs in /etc/subuid and /etc/subgid, which most distributions give everybody.
#
# The container's home (its .deb cache, its own SDL build against Ubuntu's C library) is kept in
# ~/.cache/kite/ubuntu-home, so a second run downloads nothing.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
stage="${KITE_STAGE:-$HOME/.cache/kite/root}"
home="$HOME/.cache/kite/ubuntu-home"
image="docker.io/library/ubuntu:24.04"
base="$HOME/.cache/kite/ubuntu-root"
base_url="https://cdimage.ubuntu.com/ubuntu-base/releases/24.04/release/ubuntu-base-24.04.5-base-amd64.tar.gz"
base_sha256="e77b6f10c2590cef872b33ee9f635a0e3fd1f57fb074c0e52b5c7f56147a0c86"

[[ -d "$stage" ]] || { echo "software/build-in-container.sh: no staged root at $stage: run build.sh first" >&2; exit 1; }
mkdir -p "$home" "$root/out"

# The tools build.py and its steps use, plus the libraries the games link that build.py takes from
# "this machine" rather than fetching (its SKIP list: X11, D-Bus, sound servers...).
packages="python3 gcc g++ libc6-dev cmake make curl ca-certificates dpkg-dev apt-utils
    libx11-6 libx11-xcb1 libxcb1 libxext6 libdbus-1-3 libsystemd0 libudev1 libasound2t64 libpulse0
    libdrm2 libbsd0 libffi8 libtinfo6 libapparmor1
    libxcomposite1 libxdamage1 libxrandr2 libxrender1 libxfixes3 libxcursor1 libxi6 libxcb-shm0
    libosmesa6 libllvm20 mesa-vulkan-drivers libvulkan1 libglu1-mesa"

# What runs inside, as its root.
inside="
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends $(echo $packages) >/dev/null
    # And the catalog's own .debs, so every library they pull in is here for ldd to find,
    # as it was on the Ubuntu machine build.py was first written on; and what packages built
    # from source build with (their build_deps).
    apt-get install -y -qq --no-install-recommends \$(python3 -c '
import tomllib
c = tomllib.load(open(\"software/packages.toml\", \"rb\"))
print(\" \".join(sorted({d for s in c.values() for d in s.get(\"debs\", []) + s.get(\"build_deps\", [])})))') >/dev/null
    python3 software/build.py
"

if command -v podman >/dev/null; then
    exec nice podman run --rm --userns=keep-id:uid=0,gid=0 \
        -v "$root:$root" -v "$stage:/stage:ro" -v "$home:/root" \
        -e HOME=/root -e KITE_STAGE=/stage -e JOBS="${JOBS:-2}" -w "$root" \
        "$image" bash -euc "$inside"
fi

if ! unshare --user --map-root-user --map-auto true 2>/dev/null; then
    echo "software/build-in-container.sh: needs podman, or a range of IDs for you in /etc/subuid and /etc/subgid" >&2
    exit 1
fi
# (As the user namespace's root, since that's who owns the files in it.)
as_root=(unshare --user --map-root-user --map-auto)
if [[ ! -f "$base/.ready" ]]; then
    echo "    downloading Ubuntu's base system"
    tarball="$HOME/.cache/kite/ubuntu-base.tar.gz"
    curl -sSLf -o "$tarball" "$base_url"
    echo "$base_sha256  $tarball" | sha256sum --check --quiet
    "${as_root[@]}" rm -rf --one-file-system "$base"
    mkdir -p "$base"
    "${as_root[@]}" tar -xzf "$tarball" -C "$base"
    rm "$tarball"
    touch "$base/.ready"
fi
exec nice "${as_root[@]}" --mount --pid --fork bash -euc '
    base=$1 root=$2 stage=$3 home=$4
    mkdir -p "$base$root" "$base/stage"
    mount --bind "$root" "$base$root"
    mount --bind "$stage" "$base/stage"
    mount --bind "$home" "$base/root"
    mount --rbind /dev "$base/dev"
    mount -t proc proc "$base/proc"
    cat /etc/resolv.conf > "$base/etc/resolv.conf"
    exec env -i HOME=/root PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C.UTF-8 KITE_STAGE=/stage JOBS="$5" \
        chroot "$base" bash -euc "cd \"$root\"; $6"
' bash "$base" "$root" "$stage" "$home" "${JOBS:-2}" "$inside"
