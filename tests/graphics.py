#!/usr/bin/env python3
"""OpenGL and Vulkan, from Software's "mesa" package (Mesa's llvmpipe and lavapipe, drawing with
the processor), through our SDL 2:

- installing a game installs Mesa first (it depends on it), and Mesa can't be removed under it;
- glcube draws with OpenGL, vkcube with Vulkan, each in a window: they say which renderer they
  got, draw frames, and the window shows the cube (not the empty background); Software's "3D
  Cube" app brings Mesa and runs glcube; MangoHud's launcher runs the Vulkan cube with its overlay;
- Neverball, a 3D game, starts and draws its title screen; so do Armagetron and FooBillard++.

Needs out/software (python3 software/build.py). Slow under emulation (no KVM): Mesa is 200 MB.

    python3 tests/graphics.py      (OUT=dir saves screenshots there)
"""

import os
import sys
import tempfile
import time

from machine import Machine, read_png

W, H = 1280, 800
results = []


def check(name, ok, detail=""):
    results.append(ok)
    print(f"{'ok  ' if ok else 'FAIL'}  {name}" + ("" if ok else f"\n      {detail!r}"))


def shot(m, name):
    path = os.path.join(os.environ.get("OUT", tempfile.gettempdir()), name)
    m.screenshot(path)
    return read_png(path)[2]


def stop_all(m):
    """Ends every background job. fresh frees a job's number only once it has noticed the job
    end, so a lone "kill %1" can miss the one started next; and a 3D program left running holds
    hundreds of MB of llvmpipe memory the next one needs. The last round is SIGKILL: a game that
    catches SIGTERM to quit cleanly can't if it's stuck (armagetronad sometimes deadlocks starting
    its sound: SDL's audio lock held while waiting for the audio thread, which wants the lock)."""
    for round in range(3):
        jobs = m.run("jobs") or ""
        numbers = [line[1:line.index("]")] for line in jobs.splitlines()
                   if line.startswith("[") and "Running" in line]
        if not numbers:
            return
        m.run(("kill -9 " if round == 2 else "kill ") + " ".join("%" + n for n in numbers))
        time.sleep(5)


def changed(a, b, x0, y0, x1, y1):
    """How many pixels in the box differ clearly between two screenshots."""
    n = 0
    for y in range(y0, y1, 4):
        for x in range(x0, x1, 4):
            n += sum(abs(p - q) for p, q in zip(a[y][x], b[y][x])) > 90
    return n


def colorful(rows, x0, y0, x1, y1):
    """How many pixels in the box are clearly colored (not the greys of windows and the console)."""
    n = 0
    for y in range(y0, y1, 4):
        for x in range(x0, x1, 4):
            r, g, b = rows[y][x]
            n += max(r, g, b) - min(r, g, b) > 60
    return n


# A 640x480 window opens centered on the default text window, then keeps that center
# (console.rs open_window); the cube is in its middle.
middle = (W // 2, 64 + 34 + 5 * 16 + 6)
box = (middle[0] - 120, middle[1] - 100, middle[0] + 120, middle[1] + 100)


with Machine(software=True) as m:
    out = m.run("pkg get neverball", timeout=1800)
    check(
        "a game brings Mesa along: it's installed first",
        out is not None
        and "1 packages it needs" in out
        and "Installed mesa" in out
        and "Installed neverball" in out
        and out.index("Installed mesa") < out.index("Installed neverball"),
        out
    )

    out = m.run("pkg remove mesa")
    check(
        "Mesa can't be removed while a game needs it",
        out is not None and "needed by neverball" in out,
        out
    )

    # The font package and the game's symlink must both survive installation.
    for path in ("/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
                 "/usr/share/games/neverball/ttf/DejaVuSans-Bold.ttf"):
        out = m.run(f"cat {path} > /dev/null; echo FONT_EXIT=$?")
        check(f"Neverball's font is readable at {path}",
              out is not None and "FONT_EXIT=0" in out, out)

    # Test OpenGL rendering.
    out = m.run("glcube --frames 10 2>&1", timeout=600)
    check(
        "glcube gets OpenGL from llvmpipe and draws",
        out is not None
        and "llvmpipe" in out
        and "10 frames" in out,
        out
    )


    m.run("glcube > /tmp/gl.log 2>&1 &")
    time.sleep(40)
    rows = shot(m, "graphics-gl.png")
    check("and its window shows the cube", colorful(rows, *box) > 50, colorful(rows, *box))
    stop_all(m)

    out = m.run("vkcube --frames 10 2>&1", timeout=600)
    check("vkcube gets Vulkan from lavapipe and draws", out is not None and "llvmpipe" in out and "10 frames" in out, out)
    m.run("vkcube > /tmp/vk.log 2>&1 &")
    time.sleep(40)
    rows = shot(m, "graphics-vk.png")
    check("and its window shows the cube (through the present layer)", colorful(rows, *box) > 50, colorful(rows, *box))
    stop_all(m)

    # The same cube as an app in Software: it brings Mesa along, and its launcher runs glcube.
    out = m.run("pkg get cube", timeout=600)
    check("the 3D Cube app installs", out is not None and "Installed cube" in out, out)
    out = m.run("cube --frames 2 2>&1", timeout=600)
    check("and its launcher draws the OpenGL cube", out is not None and "2 frames" in out, out)

    # MangoHud: its launcher turns the overlay on and runs the program (here, the Vulkan cube).
    out = m.run("pkg get mangohud", timeout=600)
    check("MangoHud installs", out is not None and "Installed mangohud" in out, out)
    out = m.run("mangohud /usr/bin/vkcube --frames 2 2>&1", timeout=600)
    check("and its launcher runs the Vulkan cube with the overlay", out is not None and "2 frames" in out, out)
    m.run("export VK_LOADER_DEBUG=layer")
    out = m.run("mangohud /usr/bin/vkcube --frames 1 2>&1", timeout=600)
    m.run("unset VK_LOADER_DEBUG")
    # The loader calls the layers from the top down: MangoHud has to draw before our present
    # layer copies the picture to the window.
    tail = (out or "").split("callstack setup to:")[-1]
    check("and its layer draws before the present layer",
          tail.find("VK_LAYER_MANGOHUD_overlay_x86_64") != -1
          and tail.find("VK_LAYER_MANGOHUD_overlay_x86_64") < tail.find("VK_LAYER_KITE_present"), out)

    m.run("neverball > /tmp/nb.log 2>&1 &")
    time.sleep(90)
    rows = shot(m, "graphics-neverball.png")
    log = m.run("cat /tmp/nb.log")
    jobs = m.run("jobs")
    check("Neverball stays running with Mesa's default worker settings",
          jobs is not None and "Running" in jobs and "neverball" in jobs
          and log is not None and "GL renderer: llvmpipe" in log, (jobs, log))
    check("Neverball starts and draws", colorful(rows, 0, 0, W, H) > 500, (colorful(rows, 0, 0, W, H), log))
    stop_all(m)

    # The other two 3D games: Armagetron's launcher is our fresh version of Debian's sh script, and
    # FooBillard++ needs the DejaVu fonts its data links to.
    out = m.run("pkg get armagetronad foobillardplus", timeout=1800)
    check("Armagetron and FooBillard++ install", out is not None and "Installed foobillardplus" in out, out)
    for game, wait in (("armagetronad", 120), ("foobillardplus", 150)):
        before = shot(m, f"graphics-{game}-before.png")
        m.run(f"{game} > /tmp/game.log 2>&1 &")
        time.sleep(wait)
        rows = shot(m, f"graphics-{game}.png")
        jobs = m.run("jobs")
        log = m.run("cat /tmp/game.log")
        # Armagetron's first screen is white on black, so not "colorful": what counts is that the
        # screen changed (a new prompt alone changes a few dozen of these samples).
        drawn = changed(before, rows, 0, 0, W, H)
        running = [line for line in (jobs or "").splitlines() if "Running" in line]
        check(f"{game} keeps running (alone) and draws",
              len(running) == 1 and game in running[0] and drawn > 1000, (jobs, drawn, log))
        stop_all(m)

print(f"{sum(results)}/{len(results)} passed")
sys.exit(0 if all(results) else 1)
