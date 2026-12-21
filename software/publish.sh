#!/usr/bin/env bash
# Puts out/software on GitHub, where every Kite's Software looks (lib/software.zig's
# `default_server`): the files of a release called "software", which each run replaces.
#
#     software/publish.sh --check     only looks whether out/software is whole
#     software/publish.sh             checks, then uploads (needs gh, logged in)
#
# .github/workflows/software.yml runs this. The index goes last, so it never names a package that
# isn't there yet. Somebody downloading in the middle of it can get a package the old index doesn't
# expect: its SHA-256 is then wrong, and Kite says so and installs nothing.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
folder="$root/out/software"
repo="${GITHUB_REPOSITORY:-XenoTechWorks/Kite}"
tag=software

python3 - "$folder" <<'PY'
import hashlib, os, sys, tarfile
folder = sys.argv[1]
try:
    paragraphs = open(f"{folder}/index").read().strip().split("\n\n")
except FileNotFoundError:
    sys.exit("software/publish.sh: no out/software/index: run software/build.py first")
names = set()
icons = tarfile.open(f"{folder}/icons.tar").getnames()
for p in paragraphs:
    f = dict(line.split(": ", 1) for line in p.splitlines())
    name, path = f["Package"], f"{folder}/{f['Package']}.tar.gz"
    data = open(path, "rb").read()
    if len(data) != int(f["Size"]) or hashlib.sha256(data).hexdigest() != f["SHA256"]:
        sys.exit(f"software/publish.sh: {name}.tar.gz isn't what the index says")
    if len(data) >= 2 << 30:
        sys.exit(f"software/publish.sh: {name}.tar.gz is over the 2 GiB GitHub takes")
    if f"{name}.png" not in icons:
        sys.exit(f"software/publish.sh: {name} has no icon")
    names.add(name)
for p in paragraphs:
    f = dict(line.split(": ", 1) for line in p.splitlines())
    for d in filter(None, f.get("Depends", "").split(", ")):
        if d not in names:
            sys.exit(f"software/publish.sh: {f['Package']} needs {d}, which isn't there")
if os.path.getsize(f"{folder}/sources.txt") == 0:
    sys.exit("software/publish.sh: sources.txt is empty")
print(f"{len(names)} packages, all as the index says")
PY
[[ "${1:-}" != "--check" ]] || exit 0

notes="The games and apps Kite's Software installs. Kite downloads them from here by itself: there's
nothing to download by hand (Kite is in the other releases).

They're made from Ubuntu 24.04's packages, by software/build.py. Each has its own free license, in
its usr/share/doc folder; sources.txt says which source package each was built from, and where it is."
if ! gh release view "$tag" -R "$repo" >/dev/null 2>&1; then
    gh release create "$tag" -R "$repo" --title "Software's packages" --notes "$notes" --prerelease --latest=false
fi
gh release upload "$tag" -R "$repo" --clobber "$folder"/*.tar.gz "$folder/icons.tar" "$folder/sources.txt"
gh release upload "$tag" -R "$repo" --clobber "$folder/index"

# What isn't in the index any more.
gh release view "$tag" -R "$repo" --json assets -q '.assets[].name' | while read -r name; do
    [[ -f "$folder/$name" ]] || gh release delete-asset "$tag" "$name" -R "$repo" --yes
done
echo "https://github.com/$repo/releases/tag/$tag"
