#!/usr/bin/env bash
# Finishes the "dconf" package (software/build.py runs this with the package's files in $TREE):
#
#   glib-compile-schemas, gio-querymodules   Ubuntu's libglib2.0-bin has them as links into GLib's
#                                            own package: the files themselves go in instead
#   GIO's module list (giomodule.cache)      so GSettings finds dconf's module (as Ubuntu's install
#                                            scripts would make it)
set -euo pipefail

multiarch="$TREE/usr/lib/x86_64-linux-gnu"
mkdir -p "$multiarch/glib-2.0"
for tool in glib-compile-schemas gio-querymodules; do
    cp /usr/lib/x86_64-linux-gnu/glib-2.0/$tool "$multiarch/glib-2.0/"
done
/usr/lib/x86_64-linux-gnu/glib-2.0/gio-querymodules "$multiarch/gio/modules"
grep -q dconf "$multiarch/gio/modules/giomodule.cache" || { echo "dconf/build.sh: dconf isn't in giomodule.cache" >&2; exit 1; }
rm -rf "$TREE/usr/lib/systemd"  # (dconf.service, for systemd; D-Bus starts it here)
