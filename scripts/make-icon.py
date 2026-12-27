#!/usr/bin/env python3
"""Generates a minimal, architectural Kestrel macOS AppIcon.icns (zero generic AI gradients).
Warm obsidian squircle with crisp geometric Kestrel wing-chevron mark in stone & forest-slate."""
import os, subprocess, tempfile, zlib, struct

def write_png(path, w, h, pixels):
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xffffffff)
    raw = bytearray()
    for y in range(h):
        raw.append(0)
        raw.extend(pixels[y*w*4:(y+1)*w*4])
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(bytes(raw), 6)) + chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)

def render_icon(size):
    buf = bytearray(size * size * 4)
    cx = cy = size / 2.0
    pad = size * 0.08
    r_corner = size * 0.22
    for y in range(size):
        for x in range(size):
            # Rounded squircle bounds
            nx = abs(x - cx) - (cx - pad - r_corner)
            ny = abs(y - cy) - (cy - pad - r_corner)
            dist = (max(nx, 0)**2 + max(ny, 0)**2)**0.5 + min(max(nx, ny), 0) - r_corner
            if dist > 0.7:
                continue
            alpha = 255 if dist < -0.7 else int(max(0, min(1, (0.7 - dist) / 1.4)) * 255)
            # Matte graphite ground #181A1D
            r, g, b = 24, 26, 29
            # Subtle inner hairline border
            if -size*0.015 < dist < 0:
                r, g, b = 58, 62, 68
            # Geometric Kestrel chevron-wing mark (normalized -1..1)
            u = (x - cx) / (size * 0.34)
            v = (y - cy) / (size * 0.34)
            # Vertical spine of K
            if -0.58 <= u <= -0.34 and -0.68 <= v <= 0.68:
                r, g, b = 242, 240, 234
            # Upper sweeping wing
            elif -0.36 <= u <= 0.66 and abs(v + 0.52 * u - 0.10) < 0.12 and v < 0.12:
                r, g, b = 242, 240, 234
            # Lower forest-slate accent wing (#68B0A1)
            elif -0.32 <= u <= 0.58 and abs(v - 0.58 * u - 0.04) < 0.12 and v > -0.02:
                r, g, b = 104, 176, 161
            idx = (y * size + x) * 4
            buf[idx] = r; buf[idx+1] = g; buf[idx+2] = b; buf[idx+3] = alpha
    return buf

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
out_icns = os.path.join(root, "Resources", "AppIcon.icns")
with tempfile.TemporaryDirectory() as td:
    iconset = os.path.join(td, "AppIcon.iconset")
    os.makedirs(iconset)
    base = 256
    px256 = render_icon(base)
    p256 = os.path.join(td, "base256.png")
    write_png(p256, base, base, px256)
    for sz in [16, 32, 64, 128, 256, 512]:
        subprocess.run(["sips", "-z", str(sz), str(sz), p256, "--out", os.path.join(iconset, f"icon_{sz}x{sz}.png")], check=True, stdout=subprocess.DEVNULL)
        if sz <= 256:
            subprocess.run(["sips", "-z", str(sz*2), str(sz*2), p256, "--out", os.path.join(iconset, f"icon_{sz}x{sz}@2x.png")], check=True, stdout=subprocess.DEVNULL)
    subprocess.run(["iconutil", "-c", "icns", iconset, "-o", out_icns], check=True)
print("Generated", out_icns)
