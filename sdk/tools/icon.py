#!/usr/bin/env python3
"""Makes an app icon for the ORION launcher: icon.pbm, 48x48, 1 bit.

    ./icon.py logo.png ../examples/myapp/icon.pbm
    ./icon.py logo.png icon.pbm --dither fs --preview icon.png
    ./icon.py --check ../examples/*/icon.pbm

The picture is fitted into 48x48 keeping its proportions, centred on white;
transparency becomes white. The default is a plain cut at mid grey, which
keeps a drawing's lines sharp; --dither fs (or atkinson, bayer4, bayer8)
renders a photo or a shaded logo with dots instead. Same algorithms and the
same brightness/contrast/gamma as image.py.

The file goes in the app's folder next to the script (`myapp/icon.pbm` for
`myapp.lua`), which becomes /apps/data/myapp/ on the card: the launcher reads
it from there, and the store installs it with the app.

Format: binary PBM (P4), "P4\\n48 48\\n" then 288 bytes, 1 = black, no
comments. The firmware reads exactly that, and --check verifies it.

Needs ffmpeg for converting (not for --check or --preview).
"""
import argparse, os, shutil, struct, subprocess, sys, zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from image import adjust, dither   # noqa: E402

SIZE = 48
HEADER = b"P4\n%d %d\n" % (SIZE, SIZE)
NBYTES = (SIZE // 8) * SIZE


def read_fitted(path, margin):
    """Decodes with ffmpeg: fitted into SIZE-2*margin, centred on white."""
    inner = SIZE - 2 * margin
    fc = (f"[0:v]format=rgba,scale={inner}:{inner}:force_original_aspect_ratio=decrease:"
          f"flags=lanczos[i];color=white:s={SIZE}x{SIZE}:d=1[b];"
          f"[b][i]overlay=(W-w)/2:(H-h)/2:format=auto,format=gray")
    cmd = ["ffmpeg", "-v", "error", "-i", path, "-filter_complex", fc,
           "-frames:v", "1", "-f", "rawvideo", "-pix_fmt", "gray", "-"]
    p = subprocess.run(cmd, capture_output=True)
    if p.returncode != 0 or len(p.stdout) < SIZE * SIZE:
        return None
    return bytearray(p.stdout[:SIZE * SIZE])


def to_pbm(bw):
    """bw: one byte per pixel, 1 = white (image.py's convention). PBM: 1 = black."""
    out = bytearray(NBYTES)
    for y in range(SIZE):
        for x in range(SIZE):
            if not bw[y * SIZE + x]:
                out[y * (SIZE // 8) + (x >> 3)] |= 0x80 >> (x & 7)
    return HEADER + bytes(out)


def parse(data):
    """Reads an icon the way the firmware does. Returns (bits, None) or
    (None, why)."""
    if data[:2] != b"P4":
        return None, "not a binary PBM (P4)"
    i, fields = 2, []
    while len(fields) < 2 and i < len(data):
        while i < len(data) and data[i:i + 1] in b" \t\r\n":
            i += 1
        if data[i:i + 1] == b"#":
            return None, "comments in the header are not read by the device"
        j = i
        while j < len(data) and data[j:j + 1].isdigit():
            j += 1
        if j == i:
            return None, "bad header"
        fields.append(int(data[i:j]))
        i = j
    i += 1                                  # the single whitespace
    if fields != [SIZE, SIZE]:
        return None, f"{fields[0] if fields else '?'}x{fields[1] if len(fields) > 1 else '?'} instead of {SIZE}x{SIZE}"
    if len(data) - i < NBYTES:
        return None, f"{len(data) - i} bytes of pixels instead of {NBYTES}"
    return data[i:i + NBYTES], None


def preview(bits, path, scale=4):
    """A PNG of the icon, enlarged, to look at it. Pure Python."""
    w = SIZE * scale
    rows = []
    for y in range(SIZE):
        row = bytearray()
        for x in range(SIZE):
            black = bits[y * (SIZE // 8) + (x >> 3)] & (0x80 >> (x & 7))
            row += (b"\x00" if black else b"\xff") * scale
        rows += [b"\0" + bytes(row)] * scale
    ch = lambda k, d: struct.pack(">I", len(d)) + k + d + struct.pack(">I", zlib.crc32(k + d))
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + ch(b"IHDR", struct.pack(">IIBBBBB", w, w, 8, 0, 0, 0, 0))
                + ch(b"IDAT", zlib.compress(b"".join(rows))) + ch(b"IEND", b""))


def main():
    ap = argparse.ArgumentParser(description="picture -> icon.pbm for the ORION launcher")
    ap.add_argument("input", nargs="*")
    ap.add_argument("output", nargs="?")
    ap.add_argument("--check", action="store_true", help="only verify icon.pbm files")
    ap.add_argument("--dither", default="threshold",
                    choices=["threshold", "fs", "atkinson", "bayer4", "bayer8"],
                    help="default threshold (sharp lines); fs for photos")
    ap.add_argument("--threshold", type=int, default=128, help="cut level, 0..255")
    ap.add_argument("--margin", type=int, default=2, help="white border in pixels (default 2)")
    ap.add_argument("--brightness", type=float, default=0.0)
    ap.add_argument("--contrast", type=float, default=1.0)
    ap.add_argument("--gamma", type=float, default=1.0)
    ap.add_argument("--invert", action="store_true")
    ap.add_argument("--preview", metavar="PNG", help="also write an enlarged PNG to look at")
    a = ap.parse_args()

    if a.check:
        files = a.input + ([a.output] if a.output else [])
        bad = 0
        for f in files:
            bits, why = parse(open(f, "rb").read())
            print(f"{f}: {'ok' if bits else why}")
            bad += bits is None
        sys.exit(1 if bad else 0)

    if len(a.input) == 2 and a.output is None:
        a.input, a.output = a.input[:1], a.input[1]
    if len(a.input) != 1:
        ap.error("give one picture and the output file (or --check files...)")
    out = a.output or "icon.pbm"
    if shutil.which("ffmpeg") is None:
        sys.exit("needs ffmpeg:  brew install ffmpeg")
    if not 0 <= a.margin < SIZE // 2:
        sys.exit("--margin must be 0..23")

    gray = read_fitted(a.input[0], a.margin)
    if gray is None:
        sys.exit(f"ffmpeg could not read {a.input[0]}")
    gray = adjust(gray, a.brightness, a.contrast, a.gamma, a.invert)
    data = to_pbm(dither(gray, SIZE, SIZE, a.dither, a.threshold))
    with open(out, "wb") as f:
        f.write(data)
    bits, why = parse(data)
    assert bits, why
    if a.preview:
        preview(bits, a.preview)
    black = sum(bin(b).count("1") for b in bits)
    print(f"{out}: {SIZE}x{SIZE}, {black} black pixels of {SIZE * SIZE}"
          + ("  (almost empty: try --threshold 160 or --invert)" if black < 40 else "")
          + ("  (almost all black: try --invert)" if black > SIZE * SIZE - 40 else ""))


if __name__ == "__main__":
    main()
