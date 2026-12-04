#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 Phosphor Works Team
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Bad Apple for Afterglow: video -> 1-bit bitmaps at one base size, in one file.
#
# Usage: convert.py --video FILE --out FILE [--width 480] [--height 360] [--ffmpeg PROGRAM]
#
# The player scales each bitmap to the pane and encodes the braille cells at
# play time, so one file serves every pane size.
#
# File format (frames.bin): one JSON header line (fps, width, height, frames,
# cuts, lit), then for each frame a 4-byte little-endian length and the zlib of
# np.packbits(bitmap) (row-major, 1 = lit).
import argparse, json, os, struct, subprocess, sys, zlib
import numpy as np

FPS = 30

# A scene cut: this share of all dots changed between two frames,
# and at least CUT_GAP frames after the last cut.
CUT_SHARE = 0.15
CUT_GAP = 10


def convert(video, width, height, out, ffmpeg="ffmpeg"):
    cmd = [ffmpeg, "-v", "error", "-i", video, "-an", "-vf",
           f"fps={FPS},scale={width}:{height}:flags=area,format=gray",
           "-f", "rawvideo", "-"]
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE)
    size = width * height
    blobs, lit, cuts = [], [], []
    prev, last_cut = None, -CUT_GAP
    while True:
        buf = proc.stdout.read(size)
        if len(buf) < size:
            break
        img = np.frombuffer(buf, dtype=np.uint8).reshape(height, width) >= 128
        n = len(blobs)
        if prev is not None:
            changed = np.count_nonzero(img ^ prev) / size
            if changed >= CUT_SHARE and n - last_cut >= CUT_GAP:
                cuts.append(n)
                last_cut = n
        prev = img
        blobs.append(zlib.compress(np.packbits(img).tobytes(), 6))
        lit.append(int(np.count_nonzero(img)))
    if proc.wait() != 0:
        sys.exit("ffmpeg failed")
    header = {"fps": FPS, "width": width, "height": height, "frames": len(blobs),
              "cuts": cuts, "lit": lit}
    tmp = out + ".tmp"
    with open(tmp, "wb") as f:
        f.write(json.dumps(header).encode() + b"\n")
        for b in blobs:
            f.write(struct.pack("<I", len(b)))
            f.write(b)
    os.replace(tmp, out)
    print(f"{out}: {len(blobs)} frames of {width}x{height} dots, {len(cuts)} cuts, "
          f"{os.path.getsize(out) // 1024} KiB", file=sys.stderr)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--width", type=int, default=480)
    ap.add_argument("--height", type=int, default=360)
    ap.add_argument("--video", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--ffmpeg", default="ffmpeg")
    a = ap.parse_args()
    convert(a.video, a.width, a.height, a.out, a.ffmpeg)


if __name__ == "__main__":
    main()
