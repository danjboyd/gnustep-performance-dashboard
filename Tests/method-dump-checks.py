#!/usr/bin/env python3
"""Verify the heap-to-image negative, the separate-image category positive,
and the library unloaded during the dump."""
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from selector_names import method_names

out = Path(sys.argv[1])

def methods(mode):
    # METHOD records and, from v0.1.17, selector references named from the
    # trace's capture-time pool.
    return method_names(out / ('method-race-' + mode + '.gstrace'))[0]

negative = (out / 'method-race-imagenext.txt').read_text()
assert 'finished cleanly: yes' in negative, negative
assert re.search(r'Method names: [1-9][0-9]* class method tables changed', negative), negative
log = (out / 'method-race-imagenext.log').read_text()
address = int(re.search(r'phantom IMP (0x[0-9a-f]+)', log).group(1), 16)
assert all(imp != address for imp, name in methods('imagenext'))
positive = methods('category')
assert any(name == '-[RaceTarget category_probe:]' for imp, name in positive), positive[-10:]
assert 'finished cleanly: yes' in (out / 'method-race-category.txt').read_text()
missing = (out / 'method-race-unavailable.txt').read_text()
assert 'finished cleanly: yes' in missing
assert re.search(r'[1-9][0-9]* method names withheld: selector table unavailable for .*method-unavailable.so', missing), missing
assert not any(name == '-[RaceTarget category_probe:]' for imp, name in methods('unavailable'))
unload = (out / 'method-race-unload.txt').read_text()
assert 'finished cleanly: yes' in unload, unload
assert re.search(r'Method names: [1-9][0-9]* class method tables changed', unload), unload
assert not any('unload_probe' in name for imp, name in methods('unload'))
print('PASS fake image selector rejected; cross-image category retained; deleted metadata withholds names explicitly; '
      'a class unloaded mid-dump is skipped and counted, none of its names emitted')
