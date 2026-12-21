**Repository:** gnustep/libs-base

**Status:** drafted 2026-12-21, filed for Daniel's review as AIManager
upstream report #115 (body blob bc72b5ee0e80, reproducer blob
60c2736219ca), not posted. Reproducer: `mapped_null_error.m` (next to
this file; it is also inline in the body).

**Checked before drafting (2026-12-21):** libs-base issues and pull
requests, open and closed, searched for "getContentsOfFile",
"dataWithContentsOfMappedFile", "NSDataMappedFile", "NULL error",
"errorPtr NULL", "initWithContentsOfFile crash" and
"NSFileReadNoSuchFileError". Hits in the same code were #918 (closed
2026-12-02, the 2 GiB length reset, fixed by 9750aec7) and #512 (closed
2025-06-21, a wrong mmap length); neither is this bug. master's log since
base-1_32_0 has one NSData.m change in getContentsOfFile (9750aec7, the
length check), which leaves the NULL write as it was. The error branches
date from 7474ed7e (2025-05-27, "NSData: Improve error handling and new
initialiser", per `git log -S NSFileReadNoSuchFileError`).

**Our workaround meanwhile:** Performance Dashboard maps files through
GSPMapFile() (v0.1.17), which passes a real error pointer.

---

**Title:** +[NSData dataWithContentsOfMappedFile:] crashes on a missing file: getContentsOfFile() writes through a NULL error pointer

### Summary

`+[NSData dataWithContentsOfMappedFile:]` crashes with a segmentation fault when the file does not exist, instead of returning nil. So do `-initWithContentsOfMappedFile:` and `-initWithContentsOfFile:options:error:` with `NSDataReadingMappedAlways` and a NULL error pointer.

`-[NSDataMappedFile initWithContentsOfFile:options:error:]` passes the caller's error pointer, which these methods leave NULL, to `getContentsOfFile()`. When the file is missing, `getContentsOfFile()` writes the error through it without checking for NULL (`Source/NSData.m`, line 331 on master 74ffadc62, the "no such file" branch). The function's other error branches write `*error` the same way: with a directory in place of the file, case 1 crashes at line 344 ("not a regular file"). On base-1_31_1 the same calls log "unable to open … No such file or directory" and return nil.

### Steps to reproduce

`mapped_null_error.m` (below) deletes `/tmp/mapped_null_error-no-such-file` and then makes one call on it, chosen by its argument (1: `+dataWithContentsOfMappedFile:`, 2: `-initWithContentsOfMappedFile:`, 3: `-initWithContentsOfFile:options:NSDataReadingMappedAlways error:NULL`).

```
gcc `gnustep-config --objc-flags` mapped_null_error.m -o mapped_null_error `gnustep-config --base-libs`
./mapped_null_error 1; ./mapped_null_error 2; ./mapped_null_error 3
```

Each prints the call it makes and then dies with SIGSEGV (exit status 139). Backtrace for case 1:

```
#0  getContentsOfFile  at NSData.m:331
#1  -[NSDataMappedFile initWithContentsOfFile:options:error:]  at NSData.m:4055
#2  +[NSData dataWithContentsOfMappedFile:]  at NSData.m:759
#3  main  at mapped_null_error.m:23
```

`mapped_null_error.m`:

```objc
/* +[NSData dataWithContentsOfMappedFile:] and the other readers that pass a
   NULL error pointer, on a file that does not exist.  Expected: nil.
   Run with an argument 1, 2 or 3 to choose the call; each call is run in
   its own process because the failure is a crash.  */
#import <Foundation/Foundation.h>
#include <stdio.h>
#include <stdlib.h>

int
main(int argc, char **argv)
{
  NSAutoreleasePool *pool = [NSAutoreleasePool new];
  NSString *path = @"/tmp/mapped_null_error-no-such-file";
  int which = argc > 1 ? atoi(argv[1]) : 1;
  NSData *data = nil;
  NSData *other = nil;

  [[NSFileManager defaultManager] removeFileAtPath: path handler: nil];
  if (which == 1)
    {
      printf("+dataWithContentsOfMappedFile: ...\n");
      fflush(stdout);
      data = [NSData dataWithContentsOfMappedFile: path];
    }
  else if (which == 2)
    {
      printf("-initWithContentsOfMappedFile: ...\n");
      fflush(stdout);
      other = [NSData alloc];
      data = [other initWithContentsOfMappedFile: path];
      [data autorelease];
    }
  else
    {
      printf("-initWithContentsOfFile:options:NSDataReadingMappedAlways error:NULL ...\n");
      fflush(stdout);
      other = [NSData alloc];
      data = [other initWithContentsOfFile: path
                                   options: NSDataReadingMappedAlways
                                     error: NULL];
      [data autorelease];
    }
  printf("returned %s\n", data == nil ? "nil" : "data");
  [pool release];
  return 0;
}
```

### Expected

nil, as on base-1_31_1, and as the non-mapped `+dataWithContentsOfFile:` returns for the same path. `getContentsOfFile()` would set the error only when it is given a pointer.

### Versions

- master 74ffadc62 (2026-12-20), built with GCC 14.2.0 and the GNU runtime (library combo gnu-gnu-gnu), Debian 13 x86_64: all three cases crash.
- base-1_32_0 (15dd3752e), built with clang against libobjc2: all three cases crash.
- base-1_31_1, built with clang against libobjc2: cases 1 and 2 return nil (case 3's option does not exist there).

Investigated, reproduced and written up with AI assistance (Claude).
