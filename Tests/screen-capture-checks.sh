#!/bin/sh
# screen-capture-checks.sh: Tests/screen-capture.py captures a 32-bit
# window by id and keeps its pixels.  On a private Xvfb, an opaque red ARGB
# window: the helper names it as captured by id, and the picture is red at
# its centre and not red outside it.  (Xvfb's root capture of this plain
# window happens to be right; GNUstep's 32-bit windows are not, which is
# why the helper never relies on the root for them.)
ROOT=$(cd "$(dirname "$0")/.." && pwd)
for tool in Xvfb xwd xwininfo cc; do
  command -v $tool >/dev/null || { echo "skip - needs $tool"; exit 0; }
done
[ -f /usr/include/X11/Xlib.h ] || { echo "skip - needs the Xlib headers"; exit 0; }
work=$(mktemp -d)
trap 'kill $app $xvfb 2>/dev/null; rm -rf "$work"' EXIT
cc -O1 "$ROOT/Tests/fixtures/argb-window.c" -o "$work/argb-window" -lX11 || exit 1
n=90
while [ -e "/tmp/.X$n-lock" ] && [ $n -lt 120 ]; do n=$((n + 1)); done
Xvfb ":$n" -screen 0 640x480x24 -nolisten tcp >/dev/null 2>&1 &
xvfb=$!
export DISPLAY=":$n"
i=0; while ! xwininfo -root >/dev/null 2>&1 && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
"$work/argb-window" & app=$!
sleep 1
out=$(python3 "$ROOT/Tests/screen-capture.py" "$work/screen.png") || exit 1
echo "$out"
case $out in *"captured by id: 0x"*"200x120+100+80"*) echo "ok   - the 32-bit window is captured by id";;
  *) echo "FAIL - the 32-bit window is captured by id"; exit 1;; esac
python3 -I - "$work/screen.png" <<'PY'
import struct, sys, zlib
data = open(sys.argv[1], 'rb').read()
w, h = struct.unpack('>II', data[16:24])
pos, idat = 8, b''
while pos < len(data):
    n, tag = struct.unpack('>I4s', data[pos:pos + 8])
    if tag == b'IDAT': idat += data[pos + 8:pos + 8 + n]
    pos += 12 + n
raw = zlib.decompress(idat)
def at(x, y):
    o = y * (1 + 3 * w) + 1 + 3 * x
    return tuple(raw[o:o + 3])
centre, outside = at(200, 140), at(20, 20)
ok = centre == (255, 0, 0) and outside != (255, 0, 0)
print('%s - the picture is red inside the window %s and not outside %s' % ('ok  ' if ok else 'FAIL', centre, outside))
sys.exit(0 if ok else 1)
PY
