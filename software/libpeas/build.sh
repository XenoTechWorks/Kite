#!/usr/bin/env bash
# Finishes the "libpeas" package (software/build.py runs this with the package's files in $TREE and
# the unpacked build-only .debs in $TOOLS): leaves out libpeas 2's Python loader (Kite has no
# Python, and it would bring all of libpython), and builds peas-check and its plugin (hello.c).
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
tool() { # a path inside one of the unpacked build-only .debs
    for d in $TOOLS; do [[ -e "$d/$1" ]] && { echo "$d/$1"; return; }; done
    echo "libpeas/build.sh: no $1 in the build tools" >&2; exit 1
}
rm -rf "$TREE/usr/lib/x86_64-linux-gnu/libpeas-2/loaders"
rmdir "$TREE/usr/lib/x86_64-linux-gnu/libpeas-2" 2>/dev/null || true

glib_include="$(tool usr/include/glib-2.0)"
cflags=(-O2 -Wall -Wextra -Werror -I"$(tool usr/include/libpeas-2)" -I"$glib_include" -I"$glib_include/gio-unix-2.0"
        -I"$(tool usr/lib/x86_64-linux-gnu/glib-2.0/include)")
libs=(-L"$TREE/lib/x86_64-linux-gnu" -l:libpeas-2.so.0 -l:libgio-2.0.so.0 -l:libgobject-2.0.so.0 -l:libglib-2.0.so.0
      -Wl,-rpath-link,"$TREE/lib/x86_64-linux-gnu")
# (libgio and the rest are the build machine's: build.py puts the same in the package afterwards.)
libs+=(-L/usr/lib/x86_64-linux-gnu)

mkdir -p "$TREE/usr/bin" "$TREE/usr/lib/x86_64-linux-gnu/peas-check"
gcc "${cflags[@]}" "$here/peas-check.c" "${libs[@]}" -o "$TREE/usr/bin/peas-check"
gcc "${cflags[@]}" -shared -fPIC "$here/hello.c" "${libs[@]}" -o "$TREE/usr/lib/x86_64-linux-gnu/peas-check/libhello.so"
cp "$here/hello.plugin" "$TREE/usr/lib/x86_64-linux-gnu/peas-check/"
