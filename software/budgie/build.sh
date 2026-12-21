#!/usr/bin/env bash
# Builds the "budgie" package (software/build.py runs this with the package's files going in
# $TREE): Budgie 10.10, the desktop, from its release, on libxfce4windowing 4.20 (how Budgie keeps
# track of windows on Wayland), which it needs newer than Ubuntu 24.04's. Everything else it uses is
# Ubuntu's (packages.toml's build_deps, installed in the build container).
#
# Left out: polkit's password dialogs and Bluetooth (no polkit or BlueZ here), its manual, and the
# check that the programs a whole Budgie session runs (swayidle, grim, gammastep...) are installed.
#
# The build takes a while, so its result is kept (~/.cache/kite/software/budgie-*), named after
# this script and the versions: change either and it's built again.
set -Eeuo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
budgie_version=10.10.4
budgie_sha256=0b2d480186d306d21427d5fbf11d47bc6e8e401ceb68940eed3b1d1fce92b32b
xfw_version=4.20.7
xfw_sha256=01320b279648ab5b13263f8d260bc5958be599e1eaac77c4503598dfcf96c8bb
# Budgie's build needs a newer meson than Ubuntu 24.04's (1.3); meson runs from its release as it is.
meson_version=1.12.1
meson_sha256=ab0a6ca09f8ef70c564c8241fb5a23957886a0b53fb58412b5e07eaf07dba743
cache="$HOME/.cache/kite/software"
jobs="${JOBS:-2}"
log="$cache/budgie-build.log"   # what the builds say; its end is shown when one fails
mkdir -p "$cache"
trap 'echo "budgie/build.sh: failed; the end of $log:" >&2; tail -40 "$log" >&2' ERR

fetch() { # url sha256 -> path of the download, kept in the cache
    local path="$cache/src/$(basename "$1")"
    mkdir -p "$cache/src"
    [[ -f "$path" ]] || { curl -sSLf -o "$path.tmp" "$1"; mv "$path.tmp" "$path"; }
    echo "$2  $path" | sha256sum --check --quiet >&2
    echo "$path"
}

shopt -s nullglob
patches=("$here"/*.patch)   # changes of ours to Budgie, if any (applied in order)
key="$(cat "$0" "${patches[@]}" | sha256sum | cut -c1-12)"
dest="$cache/budgie-$budgie_version-$key"
if [[ ! -d "$dest" ]]; then
    budgie_tar="$(fetch "https://github.com/BuddiesOfBudgie/budgie-desktop/releases/download/v$budgie_version/budgie-desktop-v$budgie_version.tar.xz" "$budgie_sha256")"
    xfw_tar="$(fetch "https://archive.xfce.org/src/xfce/libxfce4windowing/${xfw_version%.*}/libxfce4windowing-$xfw_version.tar.bz2" "$xfw_sha256")"
    meson_tar="$(fetch "https://github.com/mesonbuild/meson/releases/download/$meson_version/meson-$meson_version.tar.gz" "$meson_sha256")"
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    : > "$log"
    out="$work/dest"

    tar -xzf "$meson_tar" -C "$work"
    meson() { python3 "$work/meson-$meson_version/meson.py" "$@"; }

    # libxfce4windowing, installed where Budgie's build finds it (with its Vala bindings and
    # introspection files), then into the package as it'll be on Kite.
    xfw="$work/xfw-root"
    tar -xjf "$xfw_tar" -C "$work"
    meson setup "$work/xfw-build" "$work/libxfce4windowing-$xfw_version" --prefix="$xfw" --libdir=lib \
        --buildtype=release -Dwayland=enabled -Dx11=enabled -Dintrospection=true -Dvala=enabled \
        -Dgtk-doc=false -Dtests=false >>"$log" 2>&1
    meson compile -C "$work/xfw-build" -j "$jobs" >>"$log" 2>&1
    meson install -C "$work/xfw-build" >>"$log" 2>&1
    mkdir -p "$out/usr/lib/x86_64-linux-gnu" "$out/usr/share"
    cp -a "$xfw"/lib/libxfce4windowing*.so.* "$out/usr/lib/x86_64-linux-gnu/"
    [[ -d "$xfw/lib/girepository-1.0" ]] && cp -a "$xfw/lib/girepository-1.0" "$out/usr/lib/x86_64-linux-gnu/"
    mkdir -p "$out/usr/share/doc/libxfce4windowing"
    cp "$work/libxfce4windowing-$xfw_version/COPYING" "$out/usr/share/doc/libxfce4windowing/copyright"

    # Ubuntu's libpeas 2 has no Vala bindings (its introspection data is there): make them.
    vapigen --library=libpeas-2 --pkg=gio-2.0 --pkg=gmodule-2.0 --directory="$xfw/share/vala/vapi" \
        /usr/share/gir-1.0/Peas-2.gir >>"$log" 2>&1
    printf 'gio-2.0\ngmodule-2.0\n' > "$xfw/share/vala/vapi/libpeas-2.deps"

    export PKG_CONFIG_PATH="$xfw/lib/pkgconfig"
    export XDG_DATA_DIRS="$xfw/share:/usr/share"   # (valac and vapigen find the .vapi there, g-ir-scanner the .gir)
    export LD_LIBRARY_PATH="$xfw/lib"
    tar -xJf "$budgie_tar" -C "$work"
    src="$work/budgie-desktop-$budgie_version"
    for p in "${patches[@]}"; do patch -s -d "$src" -p1 < "$p"; done
    cp "$xfw"/share/vala/vapi/{libxfce4windowing-0,libpeas-2}.* "$src/vapi/"   # (where valac is told to look)
    meson setup "$work/build" "$src" --prefix=/usr --libdir=lib/x86_64-linux-gnu --sysconfdir=/etc \
        --buildtype=release -Dwith-runtime-dependencies=false -Dwith-gtk-doc=false -Dwith-polkit=false \
        -Dwith-bluetooth=false -Dgsd-libexecdir=/usr/libexec -Dxdp-libexecdir=/usr/libexec \
        -Dlabwc-bindir=/usr/bin -Dbudgie-session-libexecdir=/usr/libexec >>"$log" 2>&1
    meson compile -C "$work/build" -j "$jobs" >>"$log" 2>&1
    DESTDIR="$out" meson install -C "$work/build" >>"$log" 2>&1
    mkdir -p "$out/usr/share/doc/budgie-desktop"
    cp "$src/LICENSE" "$out/usr/share/doc/budgie-desktop/copyright"
    cat "$src/LICENSE.LGPL2.1" >> "$out/usr/share/doc/budgie-desktop/copyright"

    mkdir -p "$cache"
    rm -rf "$dest.tmp"
    mv "$out" "$dest.tmp"
    mv "$dest.tmp" "$dest"
fi
cp -a "$dest/." "$TREE/"

# What Kite does without: translations, headers and the files only builds read.
rm -rf "$TREE/usr/share/locale" "$TREE/usr/include" "$TREE/usr/share/vala" "$TREE/usr/share/gir-1.0" \
    "$TREE/usr/lib/x86_64-linux-gnu/pkgconfig" "$TREE/usr/share/gtk-doc"
find "$TREE" -name '*.la' -delete

# Libraries go where the system keeps them (build.py did this for the .debs before this ran).
lib="$TREE/lib/x86_64-linux-gnu"
mkdir -p "$lib"
find "$TREE/usr/lib/x86_64-linux-gnu" -maxdepth 1 \( -type f -o -type l \) -exec mv -t "$lib" {} +

# Its settings schemas, compiled in a folder of their own (the "gtk" package has the system's), which
# the launcher points GSettings at.
schemas="$TREE/usr/share/budgie-desktop/schemas"
mkdir -p "$schemas"
mv "$TREE"/usr/share/glib-2.0/schemas/*.xml "$schemas/"
[[ -n "$(ls "$TREE"/usr/share/glib-2.0/schemas 2>/dev/null)" ]] && mv "$TREE"/usr/share/glib-2.0/schemas/* "$schemas/"
rm -rf "$TREE/usr/share/glib-2.0"
# With the ones Budgie reads from GNOME's settings daemon and mutter (Ubuntu's, installed for the
# build), and the GNOME enums they're written with. (org.gnome.desktop.* are the "gtk" package's.)
for f in /usr/share/glib-2.0/schemas/{org.gnome.settings-daemon.*,org.gnome.mutter.*,org.gnome.desktop.enums}.xml; do
    cp "$f" "$schemas/"
done
/usr/lib/x86_64-linux-gnu/glib-2.0/glib-compile-schemas "$schemas"

# The panel, as Kite starts it: with its schemas, and Budgie's libraries (some are in a folder of
# their own, found through RUNPATH).
mv "$TREE/usr/bin/budgie-panel" "$TREE/usr/bin/budgie-panel.real"
cat > "$TREE/usr/bin/budgie-panel" <<'EOF'
#!/bin/fresh
# Budgie's panel, with its settings schemas (in a folder of their own: the system's are GTK's).
export GSETTINGS_SCHEMA_DIR=/usr/share/budgie-desktop/schemas
exec /usr/bin/budgie-panel.real "$@"
EOF
chmod 755 "$TREE/usr/bin/budgie-panel"
