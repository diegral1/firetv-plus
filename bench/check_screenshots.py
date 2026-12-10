#!/usr/bin/env python3
"""Visual sanity check for Fire TV screenshots (no blank / black / solid frames).

Every file must be a real PNG at a TV resolution and must carry actual picture content:
  * dimensions 1920x1080 or 3840x2160 (the AFTMM reports 1920x1080 at 320 dpi)
  * file size > 20 KB (a solid-colour 1080p PNG compresses to a few KB)
  * mean luminance >= 8 (not black)
  * luminance standard deviation >= 6 (not a flat/solid frame)
  * at least 16 distinct grey levels (not a 2-colour artefact)
  * near-black pixel fraction < 98 %

Uses Pillow when available (fast histogram path) and falls back to a pure-stdlib PNG decoder,
so the check also works on a host without Pillow.

Usage:
    python3 scripts/check_screenshots.py results/screenshots/round2/*.png
    python3 scripts/check_screenshots.py --json out.json results/screenshots/round2
Exit code 0 = every file passed, 1 = at least one failure.
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import struct
import sys
import zlib

VALID_SIZES = {(1920, 1080), (3840, 2160)}
MIN_BYTES = 20 * 1024
MIN_MEAN = 8.0
MIN_STDDEV = 6.0
MIN_UNIQUE = 16
MAX_NEAR_BLACK_FRACTION = 0.98
NEAR_BLACK_LEVEL = 12


def png_header(path):
    """Return (width, height, bit_depth, colour_type, interlace) from IHDR."""
    with open(path, "rb") as fh:
        head = fh.read(33)
    if len(head) < 33 or head[:8] != b"\x89PNG\r\n\x1a\n" or head[12:16] != b"IHDR":
        raise ValueError("not a PNG (bad signature/IHDR)")
    width, height, depth, colour, _comp, _filt, interlace = struct.unpack(
        ">IIBBBBB", head[16:29])
    return width, height, depth, colour, interlace


def stats_pillow(path):
    from PIL import Image  # imported lazily; optional

    with Image.open(path) as img:
        img.load()
        width, height = img.size
        grey = img.convert("L")
        hist = grey.histogram()
    total = float(sum(hist)) or 1.0
    mean = sum(i * c for i, c in enumerate(hist)) / total
    var = sum((i - mean) ** 2 * c for i, c in enumerate(hist)) / total
    unique = sum(1 for c in hist if c)
    near_black = sum(hist[:NEAR_BLACK_LEVEL + 1]) / total
    return {"width": width, "height": height, "mean": mean,
            "stddev": var ** 0.5, "unique": unique, "near_black": near_black}


def _unfilter(raw, width, height, channels):
    stride = width * channels
    prev = bytearray(stride)
    pos = 0
    out = bytearray(stride * height)
    for y in range(height):
        ftype = raw[pos]
        pos += 1
        line = bytearray(raw[pos:pos + stride])
        pos += stride
        if ftype == 0:
            pass
        elif ftype == 1:      # Sub
            for x in range(channels, stride):
                line[x] = (line[x] + line[x - channels]) & 0xFF
        elif ftype == 2:      # Up
            for x in range(stride):
                line[x] = (line[x] + prev[x]) & 0xFF
        elif ftype == 3:      # Average
            for x in range(stride):
                left = line[x - channels] if x >= channels else 0
                line[x] = (line[x] + ((left + prev[x]) >> 1)) & 0xFF
        elif ftype == 4:      # Paeth
            for x in range(stride):
                a = line[x - channels] if x >= channels else 0
                b = prev[x]
                c = prev[x - channels] if x >= channels else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                line[x] = (line[x] + pr) & 0xFF
        else:
            raise ValueError("unsupported PNG filter %d" % ftype)
        out[y * stride:(y + 1) * stride] = line
        prev = line
    return out, stride


def stats_stdlib(path):
    with open(path, "rb") as fh:
        data = fh.read()
    pos = 8
    width = height = depth = colour = interlace = None
    idat = []
    while pos + 8 <= len(data):
        length = struct.unpack(">I", data[pos:pos + 4])[0]
        ctype = data[pos + 4:pos + 8]
        chunk = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR":
            width, height, depth, colour, _c, _f, interlace = struct.unpack(
                ">IIBBBBB", chunk)
        elif ctype == b"IDAT":
            idat.append(chunk)
        elif ctype == b"IEND":
            break
    if depth != 8 or colour not in (2, 6) or interlace != 0:
        raise ValueError("stdlib fallback supports only non-interlaced 8-bit RGB/RGBA")
    channels = 3 if colour == 2 else 4
    raw = zlib.decompress(b"".join(idat))
    pixels, stride = _unfilter(raw, width, height, channels)

    total = 0
    sumsq = 0.0
    count = 0
    near_black = 0
    levels = [0] * 256
    step = max(1, width // 480)          # sample ~480 columns per row for speed
    for y in range(0, height, 2):
        row = pixels[y * stride:(y + 1) * stride]
        for x in range(0, width, step):
            i = x * channels
            r, g, b = row[i], row[i + 1], row[i + 2]
            lum = (299 * r + 587 * g + 114 * b) // 1000
            levels[lum] += 1
            total += lum
            sumsq += lum * lum
            count += 1
            if lum <= NEAR_BLACK_LEVEL:
                near_black += 1
    mean = total / float(count or 1)
    var = max(0.0, sumsq / float(count or 1) - mean * mean)
    return {"width": width, "height": height, "mean": mean,
            "stddev": var ** 0.5, "unique": sum(1 for c in levels if c),
            "near_black": near_black / float(count or 1)}


def analyse(path):
    result = {"file": os.path.basename(path), "path": os.path.abspath(path),
              "size_bytes": os.path.getsize(path), "ok": False, "reasons": []}
    try:
        width, height, _depth, _colour, _interlace = png_header(path)
        result["width"], result["height"] = width, height
        try:
            stats = stats_pillow(path)
            result["decoder"] = "pillow"
        except Exception:
            stats = stats_stdlib(path)
            result["decoder"] = "stdlib"
        result.update({k: stats[k] for k in ("mean", "stddev", "unique", "near_black")})
    except Exception as exc:  # noqa: BLE001
        result["reasons"].append("unreadable PNG: %s" % exc)
        return result

    if result["size_bytes"] <= MIN_BYTES:
        result["reasons"].append("file <= 20 KB (%d B)" % result["size_bytes"])
    if (result["width"], result["height"]) not in VALID_SIZES:
        result["reasons"].append(
            "unexpected size %dx%d (want 1920x1080 or 3840x2160)"
            % (result["width"], result["height"]))
    if result["mean"] < MIN_MEAN:
        result["reasons"].append("black frame (mean %.1f < %.0f)"
                                 % (result["mean"], MIN_MEAN))
    if result["stddev"] < MIN_STDDEV:
        result["reasons"].append("blank/solid frame (stddev %.1f < %.0f)"
                                 % (result["stddev"], MIN_STDDEV))
    if result["unique"] < MIN_UNIQUE:
        result["reasons"].append("too few grey levels (%d < %d)"
                                 % (result["unique"], MIN_UNIQUE))
    if result["near_black"] >= MAX_NEAR_BLACK_FRACTION:
        result["reasons"].append("almost entirely black (%.1f%%)"
                                 % (result["near_black"] * 100.0))
    result["ok"] = not result["reasons"]
    return result


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("paths", nargs="+", help="PNG files or directories")
    ap.add_argument("--json", help="write the machine-readable results here")
    args = ap.parse_args()

    files = []
    for p in args.paths:
        if os.path.isdir(p):
            files.extend(sorted(glob.glob(os.path.join(p, "*.png"))))
        else:
            files.append(p)
    if not files:
        print("no PNG files found", file=sys.stderr)
        return 1

    results = [analyse(p) for p in files]

    print(f"{'file':38} {'size':>9} {'dimensions':>11} {'mean':>6} "
          f"{'stddev':>7} {'levels':>6}  result")
    print("-" * 92)
    failures = 0
    for r in results:
        if r["ok"]:
            status = "PASS"
        else:
            failures += 1
            status = "FAIL: " + "; ".join(r["reasons"])
        dims = ("%dx%d" % (r.get("width", 0), r.get("height", 0)))
        print(f"{r['file']:38} {r['size_bytes']:>8}B {dims:>11} "
              f"{r.get('mean', 0):>6.1f} {r.get('stddev', 0):>7.1f} "
              f"{r.get('unique', 0):>6}  {status}")

    print("-" * 92)
    print(f"{len(results) - failures}/{len(results)} screenshots passed "
          f"(valid PNG, non-black, non-blank, >20 KB)")

    if args.json:
        os.makedirs(os.path.dirname(os.path.abspath(args.json)), exist_ok=True)
        with open(args.json, "w", encoding="utf-8") as fh:
            json.dump({"results": results, "failures": failures}, fh, indent=2)
        print(f"json: {args.json}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
