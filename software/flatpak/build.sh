#!/usr/bin/env bash
# Finishes the "flatpak" package (software/build.py runs this with the package's files in $TREE):
#
#   the triggers    what Flatpak runs after installing an app (to list its .desktop files, icons and
#                   file types) are /bin/sh scripts; Kite's /bin/sh is its own shell, which isn't a
#                   POSIX one, so they run with dash, which comes with the package
#   library paths Flatpak starts bubblewrap and xdg-dbus-proxy with an environment of its own, without
#                   Kite's LD_LIBRARY_PATH, which is how programs find the libraries packages bring
#                   (/lib/x86_64-linux-gnu): those two get the same path built in (an RPATH, which
#                   the libraries they load use too), in the same order (the system's first)
#   systemd's files Kite has no systemd: its units, user units and environment generators go
set -euo pipefail

for program in usr/bin/bwrap usr/bin/xdg-dbus-proxy; do
    patchelf --force-rpath --set-rpath /usr/lib:/usr/lib64:/lib/x86_64-linux-gnu:/usr/lib/x86_64-linux-gnu "$TREE/$program"
done

triggers="$TREE/usr/share/flatpak/triggers"
[ -d "$triggers" ] || { echo "flatpak/build.sh: no triggers in the package" >&2; exit 1; }
for trigger in "$triggers"/*.trigger; do
    sed -i '1s|^#!/bin/sh$|#!/usr/bin/dash|' "$trigger"
    head -n1 "$trigger" | grep -qx '#!/usr/bin/dash' || { echo "flatpak/build.sh: $trigger doesn't start with #!/bin/sh" >&2; exit 1; }
done
[ -x "$TREE/usr/bin/dash" ] || { echo "flatpak/build.sh: dash is missing" >&2; exit 1; }
rm -rf "$TREE/usr/lib/systemd" "$TREE/usr/lib/sysusers.d" "$TREE/usr/lib/tmpfiles.d"
