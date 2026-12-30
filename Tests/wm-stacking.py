#!/usr/bin/env python3
"""Read window stacking from the window manager for GUI checks.

GUI checks must not infer stacking from a root screenshot: xwd cannot
capture 32-bit (ARGB) windows, and a screenshot of the update alert once
reported it hidden when it was on top. This reads the order instead:

- the window manager's _NET_CLIENT_LIST_STACKING on the root window
  (EWMH, bottom to top), when a window manager sets it;
- otherwise the X server's own stacking of the root's mapped children
  (XQueryTree through xwininfo), which is exact when no window manager
  reparents windows. --require-wm refuses this fallback.

Usage (DISPLAY must be set):
  wm-stacking.py list                 windows bottom to top, with the source
  wm-stacking.py top NAME             exit 0 if NAME is the topmost window
  wm-stacking.py above NAME OTHER     exit 0 if NAME is stacked above OTHER
NAME matches a window's title exactly (_NET_WM_NAME, else WM_NAME).
Exit 2 when a named window is not found or the order cannot be read.
"""
import argparse
import re
import subprocess
import sys


def output(*args):
    r = subprocess.run(list(args), capture_output=True, text=True)
    return r.stdout if r.returncode == 0 else None


def title(window):
    text = output('xprop', '-id', window, '_NET_WM_NAME', 'WM_NAME') or ''
    for prop in ('_NET_WM_NAME', 'WM_NAME'):
        m = re.search(r'^%s\([^)]*\) = "(.*)"$' % prop, text, re.M)
        if m:
            return m.group(1).encode().decode('unicode_escape')
    return None


def wm_stack():
    text = output('xprop', '-root', '_NET_CLIENT_LIST_STACKING')
    m = re.search(r'_NET_CLIENT_LIST_STACKING\([^)]*\)(?::| =)\s*(.*)$', text or '', re.M)
    if not m or 'not found' in text or 'no such atom' in text:
        return None
    ids = re.findall(r'(0x[0-9a-fA-F]+|\d+)', m.group(1).replace('window id #', ''))
    return ['0x%x' % int(i, 0) for i in ids]


def server_stack():
    text = output('xwininfo', '-root', '-children')
    if text is None:
        return None
    # xwininfo lists children top first; keep viewable ones, bottom to top.
    ids = re.findall(r'^\s+(0x[0-9a-f]+) ', text, re.M)
    viewable = []
    for window in ids:
        info = output('xwininfo', '-id', window) or ''
        if 'Map State: IsViewable' in info:
            viewable.append(window)
    return list(reversed(viewable))


def stacking(require_wm):
    stack = wm_stack()
    if stack is not None:
        return stack, '_NET_CLIENT_LIST_STACKING'
    if require_wm:
        return None, 'no window manager sets _NET_CLIENT_LIST_STACKING'
    stack = server_stack()
    return stack, 'X server stacking (no window manager)'


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--require-wm', action='store_true')
    parser.add_argument('command', choices=['list', 'top', 'above'])
    parser.add_argument('names', nargs='*')
    args = parser.parse_args()
    if len(args.names) != {'list': 0, 'top': 1, 'above': 2}[args.command]:
        parser.error('wrong number of window names for ' + args.command)
    stack, source = stacking(args.require_wm)
    if stack is None:
        print('cannot read stacking: ' + source)
        return 2
    titled = [(w, title(w)) for w in stack]
    if args.command == 'list':
        print('source: ' + source)
        for window, name in titled:
            print('%s %s' % (window, name if name is not None else '(no title)'))
        return 0
    positions = {}
    for index, (window, name) in enumerate(titled):
        if name in args.names:
            positions[name] = index  # the topmost window of that title
    missing = [n for n in args.names if n not in positions]
    if missing:
        print('not in the stacking order (%s): %s' % (source, ', '.join(missing)))
        return 2
    if args.command == 'top':
        ok = positions[args.names[0]] == len(titled) - 1
        print('%s is %sthe topmost window (%s)' % (args.names[0], '' if ok else 'not ', source))
    else:
        ok = positions[args.names[0]] > positions[args.names[1]]
        print('%s is %s %s (%s)' % (args.names[0], 'above' if ok else 'below', args.names[1], source))
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
