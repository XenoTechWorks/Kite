#!/usr/bin/env bash
# Finishes the "gtk" package (software/build.py runs this with the package's files in $TREE and the
# unpacked build-only .debs in $TOOLS). It does what Ubuntu's install scripts would, since Kite
# doesn't run them, and sets GTK up for Kite:
#
#   the settings schemas, compiled     GTK and GLib abort when they ask for a setting with none
#   the image loaders' list            so GTK finds the SVG loader for its symbolic icons
#   the MIME database                  which is how the loaders are picked
#   the icon caches                    so looking up an icon doesn't read every folder
#   adw-gtk3                           GTK 3 apps in GTK 4's look (github.com/lassekongo83/adw-gtk3)
#   the dark theme and Kite's fonts    as defaults: Inter for text, JetBrains Mono for code, also
#                                      for web pages' sans-serif, serif and monospace (fontconfig)
#
# And it leaves out what Kite can't use: printing through CUPS, translations, GTK's own tests.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
multiarch="$TREE/usr/lib/x86_64-linux-gnu"
tool() { # a path inside one of the unpacked build-only .debs
    for d in $TOOLS; do [[ -e "$d/$1" ]] && { echo "$d/$1"; return; }; done
    echo "gtk/build.sh: no $1 in the build tools" >&2; exit 1
}

# What Kite has no use for.
rm -rf "$TREE/usr/share/locale" "$TREE/usr/libexec/installed-tests" "$TREE/usr/share/installed-tests" \
    "$TREE/usr/share/doc/gtk-3-examples/examples" "$TREE/usr/share/doc/gtk-4-examples/examples" \
    "$multiarch"/gtk-*/*/printbackends/libprintbackend-cups.so \
    "$TREE"/usr/bin/gtk3-demo-application "$TREE"/usr/bin/gtk4-demo-application \
    "$TREE"/usr/bin/gtk4-node-editor "$TREE"/usr/bin/gtk4-print-editor

# adw-gtk3, a fixed release.
adw_version=6.5
adw_sha256=a81780fadfc432be0fc3d89c4ebb41aa28e4f032d42c36f9789c57dd10cfa41c
adw="$HOME/.cache/kite/software/adw-gtk3v$adw_version.tar.xz"
if [[ ! -f "$adw" ]]; then
    curl -sSLf -o "$adw.tmp" "https://github.com/lassekongo83/adw-gtk3/releases/download/v$adw_version/adw-gtk3v$adw_version.tar.xz"
    mv "$adw.tmp" "$adw"
fi
echo "$adw_sha256  $adw" | sha256sum --check --quiet
mkdir -p "$TREE/usr/share/themes"
tar -xJf "$adw" -C "$TREE/usr/share/themes"
# Its gtk-4.0 folders only rename colors for libadwaita apps: a plain GTK 4 app given them gets no
# styles at all (no window backgrounds). Without them, GTK 4 uses its own Adwaita, dark.
rm -rf "$TREE"/usr/share/themes/adw-gtk3*/gtk-4.0
mkdir -p "$TREE/usr/share/doc/adw-gtk3"
cat > "$TREE/usr/share/doc/adw-gtk3/copyright" <<EOF
adw-gtk3 $adw_version, the theme from libadwaita ported to GTK 3, by Lasse Kongo and contributors.
https://github.com/lassekongo83/adw-gtk3

It's free software under the GNU Lesser General Public License, version 2.1:
https://github.com/lassekongo83/adw-gtk3/blob/main/LICENSE
EOF

# Kite's fonts for the generic families web pages and apps ask for: Inter for sans-serif (and serif,
# which Kite has no face for: a sans face reads better there than code's), JetBrains Mono for
# monospace. Without this fontconfig tries DejaVu and Liberation, which aren't here, and Firefox
# set Wikipedia in JetBrains Mono. (50 comes before fontconfig's own 60-latin list.)
mkdir -p "$TREE/etc/fonts/conf.d"
cat > "$TREE/etc/fonts/conf.d/50-kite.conf" <<'EOF'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig>
  <alias><family>sans-serif</family><prefer><family>Inter</family></prefer></alias>
  <alias><family>serif</family><prefer><family>Inter</family></prefer></alias>
  <alias><family>monospace</family><prefer><family>JetBrains Mono</family></prefer></alias>
  <alias><family>system-ui</family><prefer><family>Inter</family></prefer></alias>
</fontconfig>
EOF

# The defaults: GTK reads these from GSettings on Wayland (there's no settings portal: no D-Bus),
# and from settings.ini for what GSettings doesn't say. GTK 3 takes adw-gtk3; GTK 4, not finding a
# GTK 4 side to it, its own Adwaita, dark.
schemas="$TREE/usr/share/glib-2.0/schemas"
cat > "$schemas/50_kite.gschema.override" <<'EOF'
[org.gnome.desktop.interface]
gtk-theme='adw-gtk3-dark'
color-scheme='prefer-dark'
icon-theme='Adwaita'
cursor-theme='Adwaita'
font-name='Inter 10'
document-font-name='Inter 10'
monospace-font-name='JetBrains Mono 10'
EOF
# (GLib's own, installed in the build container with GTK: libglib2.0-bin only links to it.)
/usr/lib/x86_64-linux-gnu/glib-2.0/glib-compile-schemas --strict "$schemas"
# GLib starts apps from .desktop files through this helper (Budgie's panel, its menu, GTK's "open
# with"), where libgio looks for it; bundling libgio for programs brings only the library.
install -D -m 755 /usr/lib/x86_64-linux-gnu/glib-2.0/gio-launch-desktop \
    "$TREE/usr/lib/x86_64-linux-gnu/glib-2.0/gio-launch-desktop"
for v in 3.0 4.0; do
    mkdir -p "$TREE/etc/gtk-$v"
    cat > "$TREE/etc/gtk-$v/settings.ini" <<EOF
[Settings]
gtk-theme-name=adw-gtk3-dark
gtk-application-prefer-dark-theme=1
gtk-icon-theme-name=Adwaita
gtk-cursor-theme-name=Adwaita
gtk-font-name=Inter 10
EOF
done

# The MIME database: gdk-pixbuf asks GIO what a file is before picking a loader, so without it no
# SVG icon loads (GTK 3 quits over the first one).
"$TREE/usr/bin/update-mime-database" "$TREE/usr/share/mime"

# The image loaders' list, with the paths they'll have on Kite.
loaders="$multiarch/gdk-pixbuf-2.0/2.10.0"
GDK_PIXBUF_MODULEDIR="$loaders/loaders" LD_LIBRARY_PATH="$TREE/lib/x86_64-linux-gnu" \
    "$multiarch/gdk-pixbuf-2.0/gdk-pixbuf-query-loaders" | sed "s|$TREE||g" > "$loaders/loaders.cache"
grep -q '"svg"' "$loaders/loaders.cache" || { echo "gtk/build.sh: no SVG loader in loaders.cache" >&2; exit 1; }

for theme in Adwaita hicolor; do
    "$(tool usr/bin/gtk-update-icon-cache)" --quiet --force --ignore-theme-index "$TREE/usr/share/icons/$theme"
done
