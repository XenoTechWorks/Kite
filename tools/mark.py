#!/usr/bin/env python3
"""Renders kernel/src/kite.svg, the mark shown while Kite starts, into kernel/src/kite.bin, which the
kernel's splash and the bootloader (boot/) both draw: "KMRK", u16 width, u16 height, then red,
green, blue and alpha for each pixel. Run it after changing the SVG.

    python3 tools/mark.py      (needs rsvg-convert and ImageMagick)
"""

import os
import struct
import subprocess

here = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "kernel/src")
png = subprocess.run(["rsvg-convert", os.path.join(here, "kite.svg")], check=True, capture_output=True).stdout
width, height = struct.unpack(">II", png[16:24])
pixels = subprocess.run(["magick", "png:-", "-colorspace", "sRGB", "-depth", "8", "rgba:-"], input=png, check=True, capture_output=True).stdout
assert len(pixels) == width * height * 4
with open(os.path.join(here, "kite.bin"), "wb") as f:
    f.write(b"KMRK" + struct.pack("<HH", width, height) + pixels)
print(f"kite.bin: {width}x{height}")
