#!/bin/sh
# wm-stacking-checks.sh: Tests/wm-stacking.py reads stacking from the
# window manager's list and from the X server, never from pixels.  On a
# private Xvfb: two X clients, raised in turn (server order); then a root
# _NET_CLIENT_LIST_STACKING set by hand that disagrees with the server
# order, which must win, as a window manager's list does.
ROOT=$(cd "$(dirname "$0")/.." && pwd)
H=$ROOT/Tests/wm-stacking.py
command -v Xvfb >/dev/null && command -v xlogo >/dev/null && command -v xmessage >/dev/null \
  && command -v xprop >/dev/null && command -v xwininfo >/dev/null && command -v xdotool >/dev/null \
  || { echo "skip - needs Xvfb, xlogo, xmessage, xprop, xwininfo and xdotool"; exit 0; }
n=90
while [ -e "/tmp/.X$n-lock" ] && [ $n -lt 120 ]; do n=$((n + 1)); done
Xvfb ":$n" -screen 0 1280x800x24 -nolisten tcp >/dev/null 2>&1 &
xvfb=$!
export DISPLAY=":$n"
failed=0
check() { if eval "$2"; then echo "ok   - $1"; else echo "FAIL - $1"; failed=1; fi; }
i=0; while ! xwininfo -root >/dev/null 2>&1 && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
xlogo -title stackA >/dev/null 2>&1 & a=$!
xmessage -title stackB hello >/dev/null 2>&1 & b=$!
wa=; wb=; i=0
while { [ -z "$wa" ] || [ -z "$wb" ]; } && [ $i -lt 50 ]; do
  sleep 0.1; i=$((i + 1))
  wa=$(xdotool search --onlyvisible --name '^stackA$' 2>/dev/null | head -1)
  wb=$(xdotool search --onlyvisible --name '^stackB$' 2>/dev/null | head -1)
done
xdotool windowraise "$wb"; sleep 0.2
check "server order: the raised window is on top" "python3 '$H' top stackB >/dev/null && python3 '$H' above stackB stackA >/dev/null"
xdotool windowraise "$wa"; sleep 0.2
check "server order: raising the other window reverses it" "python3 '$H' top stackA >/dev/null && python3 '$H' above stackA stackB >/dev/null"
check "--require-wm refuses the server order when no window manager runs" "python3 '$H' --require-wm top stackA >/dev/null; [ \$? = 2 ]"
xprop -root -f _NET_CLIENT_LIST_STACKING 32x -set _NET_CLIENT_LIST_STACKING "$wa,$wb"
check "the window manager's list wins over the server order" "python3 '$H' --require-wm top stackB >/dev/null && python3 '$H' above stackB stackA >/dev/null"
check "a window not in the list is reported, exit 2" "python3 '$H' top nosuchwindow >/dev/null; [ \$? = 2 ]"
kill $a $b $xvfb 2>/dev/null
wait 2>/dev/null
exit $failed
