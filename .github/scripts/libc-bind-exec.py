#!/usr/bin/env python3
# .github/scripts/libc-bind-exec.py - libc-e2e-ci.sh run's binder, inside
# its private mount namespace.
#
# Binds every PD_BINDS pair (SOURCE=TARGET) with mount(2) from this one
# process, then execs the command after "--".  No other program runs
# between the first bind and the last: a separate mount(8) per file would
# start with the runner's ld.so and the pinned libc.so.6 (or the reverse)
# half-bound, and glibc's private ld.so/libc interface differs between
# builds (on Ubuntu's runner: "symbol lookup error: ... libc.so.6:
# undefined symbol: __nptl_change_stack_perm, version GLIBC_PRIVATE").
# This interpreter was loaded before the first bind and imports nothing
# after it; the exec'd command starts on the complete pinned set.
#
# Then the guard: at least 2 binds, libc.so.6 and PD_LOADER among them,
# and /lib/PD_MULTIARCH/libc.so.6 must now be build PD_BUILD_ID.
import ctypes
import os
import struct
import sys

MS_BIND = 4096


def build_id(path):
    """The GNU build ID of a 64-bit little-endian ELF file, from PT_NOTE."""
    with open(path, 'rb') as f:
        data = f.read()
    if data[:4] != b'\x7fELF' or data[4] != 2 or data[5] != 1:
        return None
    phoff, = struct.unpack_from('<Q', data, 0x20)
    phentsize, phnum = struct.unpack_from('<HH', data, 0x36)
    for i in range(phnum):
        p_type, _, p_offset, _, _, p_filesz = struct.unpack_from(
            '<IIQQQQ', data, phoff + i * phentsize)
        if p_type != 4:
            continue
        at, end = p_offset, p_offset + p_filesz
        while at + 12 <= end:
            namesz, descsz, kind = struct.unpack_from('<III', data, at)
            name = at + 12
            desc = name + ((namesz + 3) & ~3)
            if kind == 3 and data[name:name + namesz] == b'GNU\0':
                return data[desc:desc + descsz].hex()
            at = desc + ((descsz + 3) & ~3)
    return None


def main():
    if '--' not in sys.argv:
        sys.exit('usage: libc-bind-exec.py -- COMMAND [ARGS...]')
    command = sys.argv[sys.argv.index('--') + 1:]
    pairs = [p.split('=', 1) for p in os.environ.get('PD_BINDS', '').split()]
    loader = os.environ['PD_LOADER']
    multiarch = os.environ['PD_MULTIARCH']
    want = os.environ['PD_BUILD_ID']
    libc = ctypes.CDLL(None, use_errno=True)
    libc.mount.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_char_p,
                           ctypes.c_ulong, ctypes.c_void_p]
    # From here to the exec: no imports and no child processes.
    n, have_libc, have_loader = 0, False, False
    for source, target in pairs:
        if libc.mount(source.encode(), target.encode(), None, MS_BIND, None) != 0:
            sys.stderr.write('libc-e2e-ci: bind %s over %s: %s\n'
                             % (source, target, os.strerror(ctypes.get_errno())))
            sys.exit(1)
        n += 1
        name = os.path.basename(source)
        have_libc = have_libc or name == 'libc.so.6'
        have_loader = have_loader or name == loader
    if n < 2 or not have_libc or not have_loader:
        sys.stderr.write('libc-e2e-ci: bound %d glibc libraries (libc.so.6: %s, %s: %s); '
                         'both are required\n' % (n, 'yes' if have_libc else 'no', loader,
                                                  'yes' if have_loader else 'no'))
        sys.exit(1)
    got = build_id('/lib/%s/libc.so.6' % multiarch)
    if got != want:
        sys.stderr.write('libc-e2e-ci: after the binds libc.so.6 is build %s, pinned %s\n'
                         % (got or 'unknown', want))
        sys.exit(1)
    sys.stdout.write('libc-e2e-ci: bound %d glibc libraries (libc.so.6 and %s among them); '
                     'libc.so.6 is now build %s (pinned)\n' % (n, loader, got))
    sys.stdout.flush()
    os.execvp(command[0], command)


main()
