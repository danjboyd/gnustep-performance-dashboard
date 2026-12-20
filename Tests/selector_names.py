"""Method names in a trace bundle, read independently of the framework.

Names come from METHOD records (type 15) and, from v0.1.17, from
SELECTOR_REF records (26) resolved through SELECTOR_IMAGE records (27) and
the bundle's selector-names.bin pool.  Little endian throughout; the layouts
are documented in Runtime/include/GSPerformance/gsp_format.h and
GSPerformance/GSPSelectorNames.m.  Test use only."""
import struct
from pathlib import Path

REC_STRING, REC_METHOD, REC_SELECTOR_REF, REC_SELECTOR_IMAGE = 1, 15, 26, 27


def records(path):
    data = Path(path).read_bytes()
    offset = struct.unpack_from('<I', data, 12)[0]
    while offset + 24 <= len(data):
        kind, flags, size = struct.unpack_from('<HHI', data, offset)
        assert size >= 24 and size % 8 == 0 and offset + size <= len(data), path
        aux = struct.unpack_from('<I', data, offset + 20)[0]
        yield kind, aux, data[offset + 24:offset + size]
        offset += size


def read_pool(bundle):
    """{(machine, build_id): {offset: name or reason}}; {} when absent."""
    path = Path(bundle) / 'selector-names.bin'
    if not path.exists():
        return {}
    data = path.read_bytes()
    assert data[:8] == b'GSPSELN\0', 'pool magic'
    version, count = struct.unpack_from('<II', data, 8)
    assert version == 1, 'pool version'
    at, pool = 16, {}
    for _ in range(count):
        machine, id_len, entries, pool_bytes, reserved = struct.unpack_from('<HHIII', data, at)
        assert 1 <= id_len <= 64 and reserved == 0 and pool_bytes % 8 == 0
        build_id = data[at + 16:at + 16 + id_len]
        at += 80
        names = data[at + 16 * entries:at + 16 * entries + pool_bytes]
        table = {}
        for e in range(entries):
            offset, where, length = struct.unpack_from('<QII', data, at + 16 * e)
            if length:
                assert names[where + length] == 0
                table[offset] = names[where:where + length].decode()
            else:
                table[offset] = where
        pool[(machine, build_id)] = table
        at += 16 * entries + pool_bytes
    assert at == len(data), 'pool length'
    return pool


def method_names(bundle):
    """[(imp, name)] from METHOD records and pool-resolved SELECTOR_REFs, and
    the number of selector references the pool could not name."""
    bundle = Path(bundle)
    pool = read_pool(bundle)
    result, unresolved = [], 0
    for stream in sorted(bundle.glob('events-*.bin')):
        strings, images, refs = {}, {}, []
        for kind, aux, payload in records(stream):
            if kind == REC_STRING:
                strings[aux] = payload.split(b'\0')[0].decode()
            elif kind == REC_METHOD:
                imp = struct.unpack_from('<Q', payload)[0]
                result.append((imp, payload[8:].split(b'\0')[0].decode()))
            elif kind == REC_SELECTOR_IMAGE:
                schema, _, nbytes, handle = struct.unpack_from('<HHIQ', payload)
                machine, id_len, spans = struct.unpack_from('<HHI', payload, 48)
                assert schema == 1 and nbytes == 120 + 24 * spans == len(payload)
                images[handle] = (machine, payload[56:56 + id_len])
            elif kind == REC_SELECTOR_REF:
                schema, _, nbytes, imp, image, offset, cls, prefix = \
                    struct.unpack_from('<HHIQQQIB', payload)
                assert schema == 1 and nbytes == 40
                refs.append((imp, image, offset, cls, chr(prefix)))
        for imp, image, offset, cls, prefix in refs:
            name = pool.get(images.get(image), {}).get(offset)
            if isinstance(name, str):
                result.append((imp, '%s[%s %s]' % (prefix, strings.get(cls, '?'), name)))
            else:
                unresolved += 1
    return result, unresolved
