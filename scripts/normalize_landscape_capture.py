#!/usr/bin/env python3
"""Normalize genuine simctl display pixels, only after app-side landscape proof.

On Intel Simulator, simctl io screenshot retains the physical display's
portrait raster even with the actual app scene in landscapeRight. Preserve
that raw PNG next to the normalized, lossless quarter-turn for inspection.
"""
import math
import re
import shutil
import struct
import subprocess
import sys
from pathlib import Path


def png_dimensions(path):
    with Path(path).open("rb") as stream:
        header = stream.read(24)
    if len(header) != 24 or header[:8] != b"\x89PNG\r\n\x1a\n" or header[12:16] != b"IHDR":
        raise ValueError(f"{path}: not a PNG header")
    width, height = struct.unpack(">II", header[16:24])
    if not width or not height:
        raise ValueError(f"{path}: empty PNG")
    return width, height


def landscape_proof(marker):
    value = Path(marker).read_text(encoding="utf-8").strip()
    match = re.fullmatch(r"landscapeRight ([0-9]+(?:\.[0-9]+)?)x([0-9]+(?:\.[0-9]+)?)", value)
    if match is None:
        raise ValueError(f"{marker}: expected actual landscapeRight scene and geometry")
    width, height = map(float, match.groups())
    if not math.isfinite(width) or not math.isfinite(height) or not width >= 500 or not width > height > 0:
        raise ValueError(f"{marker}: invalid landscape workspace {width}x{height}")
    return width, height


def normalize(marker, raw, target, *, rotate=None):
    landscape_proof(marker)
    raw, target = Path(raw), Path(target)
    if raw.resolve() == target.resolve():
        raise ValueError("Keep the raw capture separate")
    width, height = png_dimensions(raw)
    if width == height:
        raise ValueError("A square simulator capture cannot establish orientation")
    if width > height:
        shutil.copyfile(raw, target)
        expected = (width, height)
    else:
        if rotate is None:
            try:
                subprocess.run(["sips", "-r", "270", str(raw), "--out", str(target)], check=True, timeout=60)
            except subprocess.TimeoutExpired as error:
                # The raw PNG remains available for diagnosis; incomplete
                # normalized output can never be mistaken for a valid capture.
                target.unlink(missing_ok=True)
                raise RuntimeError(f"Landscape rotation timed out: {raw.name}") from error
        else:
            rotate(raw, target)
        expected = (height, width)
    if png_dimensions(target) != expected:
        raise ValueError(f"{target}: normalized raster does not have the expected dimensions")
    return expected


if __name__ == "__main__":
    if len(sys.argv) != 4:
        sys.exit("Usage: normalize_landscape_capture.py <scene marker> <raw PNG> <landscape PNG>")
    print("Normalized landscape screenshot:", normalize(*sys.argv[1:]))
