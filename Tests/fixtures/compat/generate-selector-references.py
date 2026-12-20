#!/usr/bin/env python3
"""Writes selector-references.gstrace: the baseline compatibility stream plus
a v0.1.17 SELECTOR_IMAGE (27) and SELECTOR_REF (26) record and the bundle's
selector-names.bin pool.  A v0.1.17 reader names the referenced method from
the pool.  Earlier readers skip both record types and keep the METHOD name;
v0.1.13-v0.1.15 were observed (2026-12-20) to attribute the referenced
method's sample to that METHOD name, the nearest one below its address,
rather than show an address.  Fixed bytes, no machine paths; run it again
only to change the fixture, and update manifest.json."""
import struct
from pathlib import Path

HERE = Path(__file__).resolve().parent
BUILD_ID = bytes(range(0x11, 0x11 + 20))


def rec(kind, payload=b'', aux=0):
    size = (24 + len(payload) + 7) & ~7
    return (struct.pack('<HHIQII', kind, 0, size, 1000000000, 4242, aux) + payload
            + bytes(size - 24 - len(payload)))


header = struct.pack('<8sIIIIQQIIII256s', b'GSPTRACE', 1, 312, 4242, 0, 1000000000, 0,
                     8, 1, 1000, 10000, b'compatibility')
thread = rec(2, b'main\0', 1)
method = rec(15, struct.pack('<Q', 0x1000100) + b'-[CompatibilityProbe survivesUnknown]\0')
string = rec(1, b'CompatibilityProbe\0', 1)
image = rec(27, struct.pack('<HHIQQQQQHHI64s', 1, 0, 120 + 24, 1, 1, 0x400000, 0x3000, 32,
                            62, len(BUILD_ID), 1, BUILD_ID)
            + struct.pack('<QQII', 0, 0x4000, 5, 0))
ref = rec(26, struct.pack('<HHIQQQIB3s', 1, 0, 40, 0x1000200, 1, 0x3010, 1, ord('-'), b''))
samples = (rec(5, struct.pack('<IHHQ', 1, 0, 10, 0x1000100), 1)
           + rec(5, struct.pack('<IHHQ', 1, 0, 5, 0x1000200), 1))
end = rec(18)

name = b'selectorReferenced:'
pool_bytes = (len(name) + 1 + 7) & ~7
pool = (b'GSPSELN\0' + struct.pack('<II', 1, 1)
        + struct.pack('<HHIII', 62, len(BUILD_ID), 1, pool_bytes, 0) + BUILD_ID.ljust(64, b'\0')
        + struct.pack('<QII', 0x3010, 0, len(name))
        + name.ljust(pool_bytes, b'\0'))

bundle = HERE / 'selector-references.gstrace'
bundle.mkdir(exist_ok=True)
(bundle / 'events-4242.bin').write_bytes(header + thread + method + string + image + ref
                                         + samples + end)
(bundle / 'selector-names.bin').write_bytes(pool)
