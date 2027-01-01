#!/usr/bin/env python3
"""Generate the 1024x1024 app icon with only the Python standard library.

The PNG is generated in CI instead of committed, so the repository stays
pure text (which also keeps snapshot pushes simple).
"""
import math
import struct
import zlib
from pathlib import Path

S = 1024
OUT = (Path(__file__).resolve().parent.parent
       / "MIBandHealth/Assets.xcassets/AppIcon.appiconset/AppIcon1024.png")


def blend(base, color, alpha):
    return tuple(int(b + (c - b) * alpha) for b, c in zip(base, color))


def main():
    # ECG polyline points (x, y)
    pts = [(300, 540), (420, 540), (470, 430), (540, 660),
           (600, 470), (640, 540), (730, 540)]
    segments = list(zip(pts, pts[1:]))

    def dist_to_segment(px, py, a, b):
        ax, ay = a
        bx, by = b
        dx, dy = bx - ax, by - ay
        t = max(0.0, min(1.0, ((px - ax) * dx + (py - ay) * dy)
                         / (dx * dx + dy * dy)))
        return math.hypot(px - (ax + t * dx), py - (ay + t * dy))

    rows = []
    for y in range(S):
        row = bytearray()
        for x in range(S):
            t = (x + y) / (2 * S)
            r, g, b = int(10 + 40 * t), int(30 + 90 * (1 - t)), int(60 + 120 * t)
            # soft glows
            d1 = math.hypot(x - 200, y - 150) / 650
            if d1 < 1:
                r, g, b = blend((r, g, b), (90, 235, 185), 0.45 * (1 - d1) ** 2)
            d2 = math.hypot(x - 875, y - 925) / 650
            if d2 < 1:
                r, g, b = blend((r, g, b), (150, 120, 255), 0.40 * (1 - d2) ** 2)
            # glass rounded square
            if 212 <= x <= 812 and 212 <= y <= 812:
                cx = min(max(x, 392), 632)
                cy = min(max(y, 392), 632)
                if math.hypot(x - cx, y - cy) <= 180:
                    r, g, b = blend((r, g, b), (255, 255, 255), 0.15)
            # ECG line
            if 280 <= x <= 750 and 400 <= y <= 690:
                d = min(dist_to_segment(x, y, a, bb) for a, bb in segments)
                if d <= 17:
                    r, g, b = (140, 255, 205)
                elif d <= 21:
                    r, g, b = blend((r, g, b), (140, 255, 205), 0.5)
            row += bytes((r, g, b))
        rows.append(b"\x00" + bytes(row))

    def chunk(kind, data):
        return (struct.pack(">I", len(data)) + kind + data
                + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF))

    png = (b"\x89PNG\r\n\x1a\n"
           + chunk(b"IHDR", struct.pack(">IIBBBBB", S, S, 8, 2, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(b"".join(rows), 6))
           + chunk(b"IEND", b""))
    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_bytes(png)
    print(f"wrote {OUT} ({len(png)} bytes)")




def surface_build_errors():
    """CI only: pre-build and emit compile errors as workflow annotations,
    which are publicly visible on the run page (logs require sign-in)."""
    import os
    import subprocess
    if not os.environ.get("GITHUB_ACTIONS"):
        return
    cmd = ["xcodebuild", "-project", "MIBandHealth.xcodeproj",
           "-scheme", "MIBandHealth", "-configuration", "Release",
           "-sdk", "iphoneos", "-destination", "generic/platform=iOS",
           "-derivedDataPath", "build",
           "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO",
           "CODE_SIGN_IDENTITY=", "build"]
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode == 0:
        print("::notice::Pre-build succeeded")
        return
    errors = [ln for ln in (proc.stdout + proc.stderr).splitlines()
              if "error:" in ln]
    seen = []
    for ln in errors:
        msg = ln.strip()
        if msg not in seen:
            seen.append(msg)
    for msg in seen[:10]:
        esc = msg.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
        print(f"::error::{esc}")
    if not seen:
        tail = (proc.stdout + proc.stderr).splitlines()[-5:]
        for ln in tail:
            esc = ln.replace("%", "%25")
            print(f"::error::{esc}")


if __name__ == "__main__":
    main()
    surface_build_errors()

# retrigger after runner capacity failure
