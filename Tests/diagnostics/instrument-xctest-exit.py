#!/usr/bin/env python3
"""Add diagnostic markers only; preserve the runner's cleanup and exit path."""
from pathlib import Path
import sys

path = Path(sys.argv[1]) / 'main.m'
source = path.read_text().replace('#include <stdio.h>', '#include <stdio.h>\n#include <stdlib.h>')
old = 'int main(int argc, char *argv[]) {'
assert source.count(old) == 1
source = source.replace(old, '''static void PDProbeAtExit(void)
{
    fprintf(stderr, "PD_PROBE atexit callback\\n");
    fflush(stderr);
}

int main(int argc, char *argv[]) {
    atexit(PDProbeAtExit);''')
old = '    exitCode = result == YES ? 0 : 1;'
assert source.count(old) == 1
source = source.replace(old, '''    fprintf(stderr, "PD_PROBE runner returned result=%d\\n", result);
    fflush(stderr);
''' + old)
old = '''cleanup:
    [pool release];
    return exitCode;'''
assert source.count(old) == 1
source = source.replace(old, '''cleanup:
    fprintf(stderr, "PD_PROBE before outer pool release exit=%d\\n", exitCode);
    fflush(stderr);
    [pool release];
    fprintf(stderr, "PD_PROBE after outer pool release, returning %d\\n", exitCode);
    fflush(stderr);
    return exitCode;''')
path.write_text(source)
