#!/usr/bin/env bash
# Builds Software's packages (out/software) inside an Ubuntu 24.04 container, for build machines
# that aren't Ubuntu (software/build.py needs apt-get, apt-cache and dpkg-deb, and works out what
# to bundle with Ubuntu's own libraries). build.sh runs this when there's podman and no apt-get.
#
#     software/build-in-container.sh        (after build.sh has staged the root)
#
# The container's home (its .deb cache, its own SDL build against Ubuntu's C library) is kept in
# ~/.cache/kernelproject2/ubuntu-home, so a second run downloads nothing.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
stage="${KP2_STAGE:-$HOME/.cache/kernelproject2/root}"
home="$HOME/.cache/kernelproject2/ubuntu-home"
image="docker.io/library/ubuntu:24.04"

[[ -d "$stage" ]] || { echo "software/build-in-container.sh: no staged root at $stage: run build.sh first" >&2; exit 1; }
command -v podman >/dev/null || { echo "software/build-in-container.sh: needs podman" >&2; exit 1; }
mkdir -p "$home"

# The tools build.py and its steps use, plus the libraries the games link that build.py takes from
# "this machine" rather than fetching (its SKIP list: X11, D-Bus, sound servers...).
packages="python3 gcc g++ libc6-dev cmake make curl ca-certificates dpkg-dev apt-utils
    libx11-6 libx11-xcb1 libxcb1 libxext6 libdbus-1-3 libsystemd0 libudev1 libasound2t64 libpulse0
    libdrm2 libbsd0 libffi8 libtinfo6 libapparmor1
    libosmesa6 libllvm20 mesa-vulkan-drivers libvulkan1 libglu1-mesa"

exec nice podman run --rm --userns=keep-id:uid=0,gid=0 \
    -v "$root:$root" -v "$stage:/stage:ro" -v "$home:/root" \
    -e HOME=/root -e KP2_STAGE=/stage -e JOBS="${JOBS:-2}" -w "$root" \
    "$image" bash -euc "
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get install -y -qq --no-install-recommends $(echo $packages) >/dev/null
        # And the catalog's own .debs, so every library they pull in is here for ldd to find,
        # as it was on the Ubuntu machine build.py was first written on.
        apt-get install -y -qq --no-install-recommends \$(python3 -c '
import tomllib
c = tomllib.load(open(\"software/packages.toml\", \"rb\"))
print(\" \".join(sorted({d for s in c.values() for d in s.get(\"debs\", [])})))') >/dev/null
        python3 software/build.py
    "
