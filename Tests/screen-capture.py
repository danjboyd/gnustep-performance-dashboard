#!/usr/bin/env python3
"""Capture the screen for GUI evidence without losing 32-bit windows.

A root capture (xwd -root, import -window root) does not contain the pixels
of a 32-bit (ARGB) window: GNUstep's windows are 32-bit, and a root capture
of the trace window once showed it painted over only about 870 of its 1160
px, in false colours. This takes the root capture and then, for every
viewable top-level window of depth 32, captures that window by id and puts
its pixels at its place on the screen. It never returns a root-only picture
of a 32-bit window.

Usage: screen-capture.py OUT.png      (DISPLAY must be set; needs xwd, xwininfo)
Prints the windows it composited. Exit 1 if a capture fails.
"""
import re
import struct
import subprocess
import sys
import tempfile
import zlib


def xwd(args):
    r = subprocess.run(['xwd', '-silent', *args], capture_output=True)
    if r.returncode or len(r.stdout) < 100:
        raise SystemExit('xwd %s failed: %s' % (' '.join(args), r.stderr.decode(errors='replace').strip()))
    return r.stdout


def pixels(data):
    """(width, height, rows of RGB bytes) from a ZPixmap 24/32 bpp xwd dump."""
    h = struct.unpack('>25I', data[:100])
    hsize, fmt, depth, w, ht, order, bpp, bpl = h[0], h[2], h[3], h[4], h[5], h[7], h[11], h[12]
    masks, ncolors = h[14:17], h[19]
    if fmt != 2 or bpp not in (24, 32):
        raise SystemExit('unsupported xwd image: format %d, %d bits per pixel' % (fmt, bpp))
    step = bpp // 8
    shifts = [(m & -m).bit_length() - 1 for m in masks]
    off = hsize + ncolors * 12
    rows = []
    for y in range(ht):
        line = data[off + y * bpl: off + y * bpl + w * step]
        out = bytearray(w * 3)
        for x in range(w):
            chunk = line[x * step:(x + 1) * step] + b'\0'
            v = int.from_bytes(chunk[:step], 'big' if order else 'little')
            out[3 * x:3 * x + 3] = bytes(((v & masks[i]) >> shifts[i]) & 0xff for i in range(3))
        rows.append(out)
    return w, ht, rows


def png(path, w, ht, rows):
    def chunk(tag, body):
        return struct.pack('>I', len(body)) + tag + body + struct.pack('>I', zlib.crc32(tag + body) & 0xffffffff)
    raw = b''.join(b'\0' + bytes(r) for r in rows)
    with open(path, 'wb') as f:
        f.write(b'\x89PNG\r\n\x1a\n' + chunk(b'IHDR', struct.pack('>IIBBBBB', w, ht, 8, 2, 0, 0, 0))
                + chunk(b'IDAT', zlib.compress(raw, 6)) + chunk(b'IEND', b''))


def windows():
    tree = subprocess.run(['xwininfo', '-root', '-children'], capture_output=True, text=True, check=True).stdout
    found = []
    # xwininfo lists children top first; paste bottom first.
    for window in reversed(re.findall(r'^\s+(0x[0-9a-f]+) ', tree, re.M)):
        info = subprocess.run(['xwininfo', '-id', window], capture_output=True, text=True).stdout
        if 'Map State: IsViewable' not in info:
            continue
        field = lambda name: int(re.search(r'%s:\s+(-?\d+)' % name, info).group(1))
        found.append((window, field('Depth'), field('Absolute upper-left X'), field('Absolute upper-left Y')))
    return found


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    w, ht, screen = pixels(xwd(['-root']))
    pasted = []
    for window, depth, x0, y0 in windows():
        if depth != 32:
            continue
        ww, wh, rows = pixels(xwd(['-id', window]))
        for y in range(wh):
            sy = y0 + y
            if 0 <= sy < ht:
                left, right = max(0, x0), min(w, x0 + ww)
                if left < right:
                    screen[sy][3 * left:3 * right] = rows[y][3 * (left - x0):3 * (right - x0)]
        pasted.append('%s %dx%d+%d+%d' % (window, ww, wh, x0, y0))
    png(sys.argv[1], w, ht, screen)
    print('screen %dx%d; 32-bit windows captured by id: %s' % (w, ht, ', '.join(pasted) or 'none'))
    return 0


if __name__ == '__main__':
    sys.exit(main())
