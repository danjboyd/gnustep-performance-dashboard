#!/usr/bin/env python3
"""Refuse the retired test display and reserved X servers before launching."""
import os
from pathlib import Path
import subprocess
ROOT = Path(__file__).resolve().parents[1]
forbidden = ':' + str(152)
files = subprocess.check_output(['git', 'ls-files', '--cached', '--others', '--exclude-standard', 'Tests'], cwd=ROOT, text=True).splitlines()
result = subprocess.run(['grep', '-nHF', '--', forbidden, *files], cwd=ROOT, text=True, capture_output=True)
assert result.returncode == 1, result.stdout + result.stderr
for number in (0, 120, 152):
    result = subprocess.run(['bash', '-c', 'source scripts/private-xvfb.sh; pd_start_private_xvfb /tmp/pd-display-must-not-start.log'],
      cwd=ROOT, env=dict(os.environ, PD_PRIVATE_X_DISPLAY=':' + str(number)), text=True, capture_output=True)
    assert result.returncode != 0 and 'require an explicit numeric display' in result.stderr, result
print('private display source and reserved-display checks passed')

# Missing archive tooling must produce a useful failure before downloads or extraction.
import legacy_reader
from unittest.mock import patch
with patch.object(legacy_reader.shutil, 'which', return_value=None):
    try:
        legacy_reader.prepare(Path('/unused-legacy-reader'))
        raise AssertionError('missing unsquashfs was accepted')
    except SystemExit as error:
        assert 'requires unsquashfs' in str(error), str(error)
