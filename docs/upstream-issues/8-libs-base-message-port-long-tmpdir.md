**Repository:** gnustep/libs-base

**Status:** drafted 2026-12-22, not posted, and not filed for review yet:
report #115 (entry 7) is waiting for Daniel, and reports are filed one at a
time. Reproducer: `message_port_long_tmpdir.m` (next to this file; it is
also inline in the body).

**Checked before drafting (2026-12-22):** libs-base issues and pull
requests, open and closed, searched for "sun_path", "NSMessagePort",
"NSMessagePort bind", "Address already in use", "TMPDIR", "socket path too
long" and "register application with ANY name" (that last one in libs-gui
too). The hits were #913 (closed 2026-11-30, base64 port names, fixed in
28cba509b), #790 (merged, accept() on the listening socket) and #737
(merged, the TMPDIR change itself); none is this bug. master's log since
base-1_32_0 changes NSMessagePort only for #911 and #913, which leave the
`strncpy` into `sun_path` as it was.

**Our workaround meanwhile:** the GUI config gate gives each case a short
private TMPDIR (v0.1.17); the release notes list it as a known limit.

---

**Title:** NSMessagePort cuts a socket path longer than sun_path without an error, so every later port fails to bind (reachable with a long TMPDIR since 1.32)

### Summary

`+[NSMessagePort new]` names its listening socket
`<NSTemporaryDirectory()>/NSMessagePort/ports/<pid>.<n>`.
`+_portWithName:listener:` copies that name into `sockaddr_un.sun_path`
with `strncpy(sockAddr.sun_path, socketName, sizeof(sockAddr.sun_path) - 1)`
(`Source/NSMessagePort.m`, line 1272 on master 74ffadc62), so a longer path
is cut with no error. The first port then binds the cut name, for example
`.../NSMessagePort/por`, while its description still gives the full name,
on which nothing listens. Every later port tries to bind the same cut name,
logs "unable to bind to … - Address already in use", and is nil.
`-connectToPort:beforeDate:` (line 406) cuts the name it connects to the same
way.

Since #737 (ee4d47b9b, in base-1_32_0), `NSTemporaryDirectory()` honours
TMPDIR, so a TMPDIR longer than about 75 bytes is enough (about 57 when the
directory is not private and a `GNUstepSecure<uid>` subdirectory is added).
TEMP and TMP, which are read first, did the same before.

In a GUI application, `-[GSServicesManager registerAsServiceProvider]`, called
from `-[NSApplication finishLaunching]`, then fails, and libs-gui shows
"Unable to register application with ANY name" before the application
delegate's `-applicationDidFinishLaunching:` runs. When it goes on, it next
fails to reach gdnc ("unable to contact GDNC server") and stops at a
"Critical Error" panel.

### Steps to reproduce

`message_port_long_tmpdir.m` (below) prints `NSTemporaryDirectory()` and makes
two message ports.

```
gcc `gnustep-config --objc-flags` message_port_long_tmpdir.m -o message_port_long_tmpdir `gnustep-config --base-libs`
mkdir -m 700 /tmp/mp-short
TMPDIR=/tmp/mp-short ./message_port_long_tmpdir
d=/tmp/mp-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
mkdir -m 700 $d
TMPDIR=$d ./message_port_long_tmpdir
```

With the short TMPDIR, both ports are made, named `…/ports/<pid>.0` and
`…/ports/<pid>.1`. With the 89-byte one:

```
unable to bind to /tmp/mp-xxx…/NSMessagePort/por - Error Domain=NSPOSIXErrorDomain Code=98 "Address already in use"
first:  <NSMessagePort 0x… file name /tmp/mp-xxx…/NSMessagePort/ports/<pid>.0>
second: nil
```

`message_port_long_tmpdir.m`:

```objc
/* NSMessagePort under a TMPDIR long enough that the socket path passes
   sun_path (108 bytes).  Expected: two distinct ports, or nil and a clear
   error for a path that does not fit.  Run it with TMPDIR set to an
   existing directory of mode 0700.  */
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <string.h>

int
main(int argc, char **argv)
{
  NSAutoreleasePool *pool = [NSAutoreleasePool new];
  printf("NSTemporaryDirectory() = %s (%zu bytes)\n",
    [NSTemporaryDirectory() fileSystemRepresentation],
    strlen([NSTemporaryDirectory() fileSystemRepresentation]));
  NSMessagePort *first = [NSMessagePort new];
  NSMessagePort *second = [NSMessagePort new];
  printf("first:  %s\n", first == nil ? "nil" : [[first description] UTF8String]);
  printf("second: %s\n", second == nil ? "nil" : [[second description] UTF8String]);
  [pool release];
  return 0;
}
```

### Expected

Either two distinct ports, or nil and a clear error (ENAMETOOLONG) for a
socket path that does not fit in `sun_path`, rather than a port bound to a
cut name. A shorter socket directory, or an abstract socket on Linux, would
avoid the limit.

### Versions

- master 74ffadc62 (2026-12-20), built with GCC 14.2.0 and the GNU runtime (library combo gnu-gnu-gnu), Debian 13 x86_64: the short TMPDIR works; the 89-byte one gives the bind error and a nil second port.
- base-1_32_0, built with clang against libobjc2: the same.
- base-1_31_1, built with clang against libobjc2: TMPDIR is ignored (`NSTemporaryDirectory()` is `/tmp/GNUstepSecure<uid>`), so both runs make two ports.

Investigated, reproduced and written up with AI assistance (Claude).
