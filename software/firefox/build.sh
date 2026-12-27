#!/usr/bin/env bash
# Puts Mozilla's own build of Firefox (ESR, unchanged) in the "firefox" package (software/build.py
# runs this with the package's files in $TREE): downloaded once, checked against the SHA-256 Mozilla
# publishes for it (SHA256SUMS in the release's folder), and unpacked into /usr/lib/firefox. A
# policy turns off what can't work here or isn't wanted: updating itself (Software does that),
# telemetry, and asking to be the default browser.
set -euo pipefail

version=153.9.0esr
sha256=59d3245692ab4522bac50a8fe06d55e5783f95fe0bae9416bc93b113d3d8bc99
url="https://ftp.mozilla.org/pub/firefox/releases/$version/linux-x86_64/en-US/firefox-$version.tar.xz"
cache="${XDG_CACHE_HOME:-$HOME/.cache}/kite-firefox"
archive="$cache/firefox-$version.tar.xz"

mkdir -p "$cache"
if [ ! -f "$archive" ]; then
    curl -fsSL -o "$archive.part" "$url"
    mv "$archive.part" "$archive"
fi
echo "$sha256  $archive" | sha256sum -c --quiet - || { rm -f "$archive"; echo "firefox/build.sh: the download isn't Mozilla's" >&2; exit 1; }

mkdir -p "$TREE/usr/lib"
tar -xJf "$archive" -C "$TREE/usr/lib"
[ -x "$TREE/usr/lib/firefox/firefox" ] || { echo "firefox/build.sh: no firefox in the archive" >&2; exit 1; }
# What reports crashes to Mozilla and updates in place: neither applies.
rm -rf "$TREE/usr/lib/firefox/crashreporter" "$TREE/usr/lib/firefox/crashhelper" \
    "$TREE/usr/lib/firefox/updater" "$TREE/usr/lib/firefox/updater.ini" "$TREE/usr/lib/firefox/update-settings.ini"

mkdir -p "$TREE/usr/lib/firefox/distribution"
cat > "$TREE/usr/lib/firefox/distribution/policies.json" <<'JSON'
{
  "policies": {
    "DisableAppUpdate": true,
    "DisableTelemetry": true,
    "DisableDefaultBrowserAgent": true,
    "DontCheckDefaultBrowser": true,
    "OverrideFirstRunPage": "",
    "OverridePostUpdatePage": ""
  }
}
JSON
