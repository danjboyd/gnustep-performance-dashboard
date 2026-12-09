#!/usr/bin/env python3
"""Require a complete, zero-skip regression log before release-only checks."""
import re
import sys
from pathlib import Path

# Tests/run.sh's counted skip, explicit nested SKIP records, and its legacy
# GUI/platform skip notices. Successful prose containing "skipped" is not one.
SKIP_RECORDS = (
    re.compile(r'^skip\s+-\s+\S', re.I),
    re.compile(r'^SKIP(?:\s|:|$)'),
    re.compile(r'^[1-9][0-9]* checks skipped \(not counted as passed\)\.$'),
    re.compile(r'^== .*\bskipped(?:\s|$)', re.I),
    re.compile(r'^\s+\([^\n]*; skipped\)$'),
    re.compile(r'^\s*\(keyboard shortcuts do not reach the app on this display:'),
    re.compile(r'^OK \(skipped=[1-9][0-9]*\)$'),
)


def skip_records(text):
    records = []
    for line in text.splitlines():
        # Successful subtests may explain ignored kernel bits using "skipped".
        if line.startswith(('ok   - ', 'PASS ')):
            continue
        if (any(pattern.search(line) for pattern in SKIP_RECORDS)
                or re.search(r'\bskip', line, re.I)):
            # Unknown skip wording is a refusal too, never implicit coverage.
            records.append(line)
    return records


def check(text):
    skips = skip_records(text)
    if skips:
        return False, 'Release gate failed: a regression check was skipped.\n' + '\n'.join(skips)
    lines = [line for line in text.splitlines() if line.strip()]
    if not lines or not re.fullmatch(r'All [1-9][0-9]* checks passed\.', lines[-1]):
        return False, 'Release gate failed: missing complete successful regression summary.'
    return True, 'Regression log is complete with no explicit skips.'


def main():
    if len(sys.argv) != 2:
        print('Usage: check-release-regression.py REGRESSION_LOG', file=sys.stderr)
        return 1
    try:
        text = Path(sys.argv[1]).read_text(encoding='utf-8')
    except (OSError, UnicodeError) as error:
        print('Release gate failed: regression log cannot be read: ' + str(error), file=sys.stderr)
        return 1
    ok, message = check(text)
    print(message, file=sys.stdout if ok else sys.stderr)
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
