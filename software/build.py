#!/usr/bin/env python3
"""Builds the packages Software offers (software/packages.toml) into out/software:

    out/software/index            what there is: one paragraph per package ("Key: value" lines)
    out/software/NAME.tar.gz      a package: its files, as they go under /, plus .package/
    out/software/icons.tar        NAME.png for each: their pictures, for the catalog
    out/software/sources.txt      the Ubuntu source packages all of it was built from, and where
                                  they are (much of it is GPL: whoever gets it may have the source)

Each package is made from Ubuntu 24.04's .debs, downloaded with `apt-get download` into
~/.cache/kite/software (nothing is installed on this machine). The libraries its programs
need come along, except the ones Kite already has (worked out against the staged root
build.sh made, with our SDL 2 standing in for Ubuntu's).

A package's .package/ holds:
    info    its paragraph from the index
    links   the paths it puts on the system, one per line: when it's installed, each becomes a
            symlink into the package's own folder. A folder no one else uses is one link; files in
            shared folders (/usr/games, the library folder, ...) are linked one by one.
    icon.png

    python3 software/build.py       (after build.sh; run inside Linux like it)
"""

import gzip
import hashlib
import io
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tomllib

here = os.path.dirname(os.path.abspath(__file__))
root = os.path.dirname(here)
out = os.path.join(root, "out", "software")
stage = os.environ.get("KITE_STAGE", os.path.expanduser("~/.cache/kite/root"))
cache = os.path.expanduser("~/.cache/kite/software")
icons = os.path.join(root, "rootfs", "usr", "share", "icons", "oxygen", "48x48")
libdir = "lib/x86_64-linux-gnu"

# Dependencies never worth fetching: what Kite has or replaces (the C library, SDL 2),
# display/audio stacks its programs cannot use, and big optional data (MIDI sound fonts).  XCB and
# Wayland libraries are deliberately not skipped: Ubuntu's netsurf-fb links its unused alternative
# surfaces into the SDL-capable binary, so the dynamic loader still has to find those libraries.
SKIP = re.compile(r"^(libc6|libgcc-s1|libstdc\+\+6|libsdl2-2\.0-0|libgl|libegl|libgles|libglx|libgbm|mesa|"
                  r"libx11|libxext|libxrandr|libxi|libxcursor|libxfixes|libxss|libxkb|"
                  r"libdecor|libdrm|libpulse|libasound2|libpipewire|libdbus|libsystemd|libudev|libibus|"
                  r"libvulkan|x11-|xkb-data|libjack|debconf|cdebconf|dpkg|perl|fonts-|libllvm|"
                  r".*soundfont.*|wamerican.*|dictionaries-common|miscfiles|emacsen-common)")
# Parts of a .deb nobody here reads.
PRUNE = ("usr/share/man", "usr/share/bash-completion", "etc/init.d", "usr/lib/systemd", "usr/share/info", "usr/share/menu", "usr/share/lintian", "usr/share/metainfo",
         "usr/share/applications", "usr/share/bug", "usr/share/doc-base")


def sh(*cmd, cwd=None, env=None):
    return subprocess.run(cmd, cwd=cwd, env=env, check=True, capture_output=True, text=True).stdout


def fail(msg):
    sys.exit(f"software/build.py: {msg}")


def installed_here(deb):
    return subprocess.run(["dpkg", "-s", deb], capture_output=True).returncode == 0


def fetch(debs):
    """Downloads these .debs (once), and returns their paths."""
    os.makedirs(f"{cache}/debs", exist_ok=True)
    paths = []
    for deb in debs:
        have = [f for f in os.listdir(f"{cache}/debs") if f.startswith(deb + "_") and f.endswith(".deb")]
        if not have:
            try:
                sh("apt-get", "download", "-q", deb, cwd=f"{cache}/debs")
            except subprocess.CalledProcessError as e:
                fail(f"can't download {deb}: {e.stderr.strip()}")
            have = [f for f in os.listdir(f"{cache}/debs") if f.startswith(deb + "_") and f.endswith(".deb")]
        paths.append(f"{cache}/debs/{sorted(have)[-1]}")
    return paths


def dependencies(debs):
    """The packages these depend on, all the way down, that might hold a library we need."""
    if not debs:
        return []
    text = sh("apt-cache", "depends", "--recurse", "--no-recommends", "--no-suggests", "--no-conflicts",
              "--no-breaks", "--no-replaces", "--no-enhances", "--no-pre-depends", *debs)
    names = {l for l in text.splitlines() if l and not l.startswith((" ", "<"))}
    return sorted(n for n in names - set(debs) if not SKIP.match(n) and not installed_here(n))


def unpacked(deb_path):
    """A .deb's files, unpacked once into the cache."""
    where = f"{cache}/unpacked/{os.path.basename(deb_path)[:-4]}"
    if not os.path.isdir(where):
        os.makedirs(where + ".tmp", exist_ok=True)
        sh("dpkg-deb", "-x", deb_path, where + ".tmp")
        os.rename(where + ".tmp", where)
    return where


def is_elf(path):
    if os.path.islink(path) or not os.path.isfile(path):
        return False
    with open(path, "rb") as f:
        return f.read(4) == b"\x7fELF"


def in_stage(rel):
    return os.path.lexists(os.path.join(stage, rel))


# The libraries packages were built expecting the system to have (written to out/software/system-libs,
# so build.sh can say when a new system no longer has one and the packages need building again).
relied_on = set()


# The Ubuntu source packages whose programs or libraries are in what's built: (name, version).
sources = set()


def note_source(fields):
    """Takes a package's "Package", "Source" and "Version", as dpkg gives them, into `sources`."""
    f = dict(line.split(": ", 1) for line in fields.splitlines() if ": " in line)
    name, _, version = f.get("Source", f["Package"]).partition(" ")
    # (The source's version is only named when it isn't the package's own.)
    sources.add((name, version.strip("()") or f["Version"]))
    return f["Package"]


def credit(lib, tree):
    """Notes where a library that goes into a package came from, and puts its copyright notice in."""
    inside = os.path.relpath(lib, f"{cache}/unpacked")
    if not inside.startswith(".."):
        deb = inside.split("/")[0]
        package = note_source(sh("dpkg-deb", "-f", f"{cache}/debs/{deb}.deb", "Package", "Source", "Version"))
        top = f"{cache}/unpacked/{deb}"
    else:
        # One of this machine's. dpkg may know it by /lib or by /usr/lib: they're the same folder.
        for path in (lib, "/usr" + lib, lib.removeprefix("/usr")):
            found = subprocess.run(["dpkg-query", "-S", path], capture_output=True, text=True)
            if found.returncode == 0:
                break
        else:
            fail(f"no package here has {lib}: can't say where its source is")
        package = note_source(sh("dpkg-query", "-W", "-f", "Package: ${Package}\nSource: ${source:Package} (${source:Version})\nVersion: ${Version}\n",
                                 found.stdout.split(": ")[0].split(",")[0]))
        top = ""
    rel = f"usr/share/doc/{package}/copyright"
    notice, dest = f"{top}/{rel}", os.path.join(tree, rel)
    if os.path.isfile(notice) and not os.path.lexists(dest) and not in_stage(rel):
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        shutil.copy(os.path.realpath(notice), dest)


def has_library(name):
    if any(in_stage(f"{d}/{name}") for d in ("lib/x86_64-linux-gnu", "usr/lib/x86_64-linux-gnu", "lib64", "lib", "usr/lib")):
        relied_on.add(name)
        return True
    return False


def files_under(tree):
    """Every file and symlink under tree, relative to it."""
    found = []
    for dirpath, dirnames, filenames in os.walk(tree):
        for name in filenames + [d for d in dirnames if os.path.islink(os.path.join(dirpath, d))]:
            found.append(os.path.relpath(os.path.join(dirpath, name), tree))
    return sorted(found)


def build(name, spec, sdl, built):
    tree = f"{cache}/build/{name}"
    shutil.rmtree(tree, ignore_errors=True)
    os.makedirs(tree)
    debs = fetch(spec.get("debs", []))
    # A package made only of our own files (a launcher for something another package has) has no
    # .debs to take a version from, so it says its own.
    # (A package built from source says its own, even when .debs come with it.)
    version = spec.get("version") or (sh("dpkg-deb", "-f", debs[0], "Version").strip() if debs else "1.0")
    for deb in debs:
        src = unpacked(deb)
        note_source(sh("dpkg-deb", "-f", deb, "Package", "Source", "Version"))
        shutil.copytree(src, tree, symlinks=True, dirs_exist_ok=True)

    # Just what's wanted: the files asked for (or everything but manuals and menus), and the
    # copyright notices whatever happens.
    keep_only = spec.get("only")
    for rel in files_under(tree):
        notice = rel.startswith("usr/share/doc/") and rel.endswith("/copyright")
        drop = (rel not in keep_only and not notice) if keep_only else (
            rel.startswith(PRUNE) or (rel.startswith("usr/share/doc/") and not notice and not os.path.islink(os.path.join(tree, rel))))
        if not drop and in_stage(rel) and not os.path.isdir(os.path.join(stage, rel)):
            print(f"    {name}: {rel} is already in the system; leaving it out")
            drop = True
        if drop:
            os.remove(os.path.join(tree, rel))
    for dirpath, _, _ in sorted(os.walk(tree, topdown=False)):
        if dirpath != tree and not os.listdir(dirpath) and not os.path.islink(dirpath):
            os.rmdir(dirpath)
    for rel, text in spec.get("files", {}).items():
        path = os.path.join(tree, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)
        os.chmod(path, 0o755 if text.startswith("#!") else 0o664)

    # Libraries go where the system keeps its own (/lib/x86_64-linux-gnu), which the dynamic
    # linker searches; folders of plugins in /usr/lib/x86_64-linux-gnu stay where they are.
    multiarch = os.path.join(tree, "usr", libdir)
    if os.path.isdir(multiarch):
        os.makedirs(os.path.join(tree, libdir), exist_ok=True)
        for entry in os.listdir(multiarch):
            here_ = os.path.join(multiarch, entry)
            if os.path.islink(here_) or os.path.isfile(here_):
                os.rename(here_, os.path.join(tree, libdir, entry))
        if not os.listdir(multiarch):
            os.removedirs(multiarch)

    # Packages it depends on (built already) provide libraries for it too.
    dep_trees = [built[d][0] for d in spec.get("depends", [])]

    # Its own build step, with build-only .debs (headers, compilers) unpacked for it, and the
    # packages it builds with installed (build-in-container.sh installs them; elsewhere, you do).
    missing = [d for d in spec.get("build_deps", []) if not installed_here(d)]
    if missing:
        fail(f"{name}: building it needs these installed: {' '.join(missing)}")
    if "script" in spec:
        tools = [unpacked(deb) for deb in fetch(spec.get("tools", []))]
        env = dict(os.environ, TREE=tree, SDL_BUILD=os.path.expanduser("~/.cache/kite/sdl2/build"),
                   TOOLS=" ".join(tools), DEP_TREES=" ".join(dep_trees))
        result = subprocess.run(["bash", os.path.join(here, spec["script"])], env=env, capture_output=True, text=True)
        if result.returncode != 0:
            fail(f"{name}: {spec['script']} failed:\n{result.stdout}{result.stderr}")

    # The libraries its programs need that the system doesn't have, from this machine or from the
    # dependencies' .debs.
    dep_dirs = []
    for deb in fetch(dependencies(spec.get("debs", []))):
        src = unpacked(deb)
        for d in ("lib/x86_64-linux-gnu", "usr/lib/x86_64-linux-gnu"):
            if os.path.isdir(f"{src}/{d}"):
                dep_dirs.append(f"{src}/{d}")
    own_dirs = sorted({os.path.dirname(os.path.join(tree, r)) for r in files_under(tree) if ".so" in os.path.basename(r)})
    provided = [os.path.join(t, libdir) for t in dep_trees]
    env = dict(os.environ, LD_LIBRARY_PATH=":".join([sdl, *own_dirs, *provided, *dep_dirs]))
    for rel in files_under(tree):
        path = os.path.join(tree, rel)
        if not is_elf(path):
            continue
        for line in sh("ldd", path, env=env).splitlines():
            line = line.strip()
            if "not found" in line:
                fail(f"{name}: {rel} needs {line.split()[0]}, and none of its dependencies has it")
            m = re.match(r"(\S+) => (/\S+)", line)
            if not m:
                continue
            soname, lib = m.groups()
            if lib.startswith(tree) or has_library(soname) or any(lib.startswith(t) for t in dep_trees):
                continue
            dest = os.path.join(tree, libdir, soname)
            if not os.path.exists(dest):
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                shutil.copy(os.path.realpath(lib), dest)
                os.chmod(dest, 0o644)
                credit(os.path.realpath(lib), tree)
    return tree, version


def stage_paths():
    """Every path in the staged root (folders included), relative to it."""
    paths = set()
    for dirpath, dirnames, filenames in os.walk(stage):
        for n in dirnames + filenames:
            paths.add(os.path.relpath(os.path.join(dirpath, n), stage))
    return paths


def same_file(a, b):
    if os.path.islink(a) or os.path.islink(b):
        return os.path.islink(a) and os.path.islink(b) and os.readlink(a) == os.readlink(b)
    with open(a, "rb") as fa, open(b, "rb") as fb:
        return fa.read() == fb.read()


def links_for(name, files, trees, base):
    """The fewest paths that, linked into this package, put all its files in place: the shallowest
    folder of each file's that the system doesn't have and no other package uses, else the file.
    A file another package has too (a library both need) must be the same in both: whichever is
    installed first provides it, and `pkg remove` hands it over to another when that one goes."""
    taken = {}
    for other, (tree, _) in trees.items():
        if other == name:
            continue
        for rel in files_under(tree):
            parts = rel.split("/")
            for i in range(1, len(parts) + 1):
                taken.setdefault("/".join(parts[:i]), []).append(os.path.join(tree, rel) if i == len(parts) else None)
    mine = trees[name][0]
    result = []
    for rel in files:
        parts = rel.split("/")
        for i in range(1, len(parts) + 1):
            head = "/".join(parts[:i])
            if head in base:
                continue
            shared = taken.get(head)
            if shared and i == len(parts):
                if not all(p and same_file(p, os.path.join(mine, rel)) for p in shared):
                    fail(f"{name}: {rel} is in another package too, and isn't the same there")
            elif shared:
                continue
            if head not in result:
                result.append(head)
            break
        else:
            fail(f"{name}: {rel} is in the system already")
    return result


def icon(spec, tree):
    pic = spec["icon"]
    path = os.path.join(icons, pic[7:] + ".png") if pic.startswith("oxygen:") else os.path.join(tree, pic)
    if not os.path.isfile(path):
        fail(f"no icon at {path}")
    return path


def paragraph(fields):
    return "".join(f"{k}: {v}\n" for k, v in fields)


def desktop_entry(name, spec, tree):
    """usr/share/applications/kite-NAME.desktop, so other desktops' menus (Budgie's) list it too:
    started the way Lumen's panel starts it, with the icon Software shows. (Debian's own
    .desktop files are left out: they name programs where the package doesn't put them.)"""
    def quoted(arg):  # the Desktop Entry spec's quoting, for an argument with spaces in it
        return '"' + "".join("\\" + c if c in '"`$\\' else c for c in arg) + '"'
    run = spec["run"]
    if spec.get("terminal"):
        command = "/bin/terminal -e " + quoted(run)
    else:
        command = "/bin/fresh -c " + quoted(run)
    path = os.path.join(tree, "usr/share/applications", f"kite-{name}.desktop")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write("[Desktop Entry]\nType=Application\n"
                f"Name={spec['title']}\nComment={spec['about'].splitlines()[0]}\n"
                f"Exec={command.replace('%', '%%')}\nIcon=/var/lib/software/{name}/.package/icon.png\n"
                f"Terminal=false\nCategories={desktop_category(spec['category'])};\n")


def desktop_category(category):
    """Software's category as a freedesktop.org main category."""
    return {"Games": "Game", "Graphics": "Graphics", "Internet": "Network", "Sound & Video": "AudioVideo",
            "Apps": "Utility"}.get(category, "System")


def write_package(name, tree, info, links, icon_path):
    """NAME.tar.gz: the tree, plus .package/, owned by root, in a fixed order (same input, same bytes)."""
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.GNU_FORMAT) as tar:
        def add(arcname, data=None, path=None):
            if path is not None:
                ti = tar.gettarinfo(path, arcname)
            else:
                ti = tarfile.TarInfo(arcname)
                ti.size, ti.mode = len(data), 0o644
            ti.uid = ti.gid = 0
            ti.uname = ti.gname = "root"
            ti.mtime = 0
            if ti.isreg():
                with open(path, "rb") if path else io.BytesIO(data) as f:
                    tar.addfile(ti, f)
            else:
                tar.addfile(ti)
        add(".package/info", info.encode())
        add(".package/links", "".join(l + "\n" for l in links).encode())
        add(".package/icon.png", path=icon_path)
        for rel in files_under(tree):
            add(rel, path=os.path.join(tree, rel))
    data = gzip.compress(buf.getvalue(), compresslevel=9, mtime=0)
    with open(os.path.join(out, name + ".tar.gz"), "wb") as f:
        f.write(data)
    return len(data), hashlib.sha256(data).hexdigest()


def main():
    if not os.path.isdir(stage):
        fail(f"no staged root at {stage}: run build.sh first")
    with open(os.path.join(here, "packages.toml"), "rb") as f:
        catalog = tomllib.load(f)
    sdl = f"{cache}/sdl"
    sh("bash", os.path.join(root, "sdl2", "build.sh"), sdl)
    shutil.rmtree(out, ignore_errors=True)
    os.makedirs(out)

    built = {}
    for name, spec in catalog.items():
        print(f"    {name}")
        for dep in spec.get("depends", []):
            if dep not in built:
                fail(f"{name} depends on {dep}, which has to come before it in packages.toml")
        built[name] = build(name, spec, sdl, built)
    for name, spec in catalog.items():
        if spec.get("run"):
            desktop_entry(name, spec, built[name][0])
    base = stage_paths()
    files = {name: files_under(tree) for name, (tree, _) in built.items()}

    index = []
    pictures = {}
    for name, spec in catalog.items():
        tree, version = built[name]
        links = links_for(name, files[name], built, base)
        installed = sum(os.lstat(os.path.join(tree, r)).st_size for r in files[name])
        fields = [("Package", name), ("Title", spec["title"]), ("Category", spec["category"]),
                  ("Version", version), ("Installed-Size", installed), ("Run", spec["run"]),
                  ("Terminal", "yes" if spec.get("terminal") else "no"), ("About", spec["about"])]
        if spec.get("depends"):
            fields.append(("Depends", ", ".join(spec["depends"])))
        pic = icon(spec, tree)
        size, sha256 = write_package(name, tree, paragraph(fields), links, pic)
        pictures[name] = pic
        index.append(paragraph(fields[:4] + [("Size", size), ("SHA256", sha256)] + fields[4:]))
        print(f"    {name} {version}: {size // 1024} KiB download, {installed // 1024} KiB installed, {len(links)} links")
    with tarfile.open(os.path.join(out, "icons.tar"), "w", format=tarfile.USTAR_FORMAT) as tar:
        for name, pic in pictures.items():
            ti = tarfile.TarInfo(name + ".png")
            ti.size = os.path.getsize(pic)
            with open(pic, "rb") as f:
                tar.addfile(ti, f)
    with open(os.path.join(out, "index"), "w") as f:
        f.write("\n".join(index))
    with open(os.path.join(out, "system-libs"), "w") as f:
        f.write("".join(n + "\n" for n in sorted(relied_on)))
    with open(os.path.join(out, "sources.txt"), "w") as f:
        f.write("The packages here were made from these Ubuntu 24.04 source packages, by software/build.py.\n\n")
        f.write("".join(f"{n} {v}\n    https://launchpad.net/ubuntu/+source/{n}/{v}\n" for n, v in sorted(sources)))


main()
