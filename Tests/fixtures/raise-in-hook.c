/* SPDX-License-Identifier: GPL-3.0-or-later */
/* raise-in-hook - an LD_PRELOAD library that makes gstrace fail in ways a
   real run rarely does, to check its cleanup and error paths:
     GSP_RENAME=fail          rename() fails (EXDEV), as moving an export
                              into place can;
     GSP_RENAME=raise         rename() raises NSMallocException, as running
                              out of memory while committing an export would.
   Exceptions are made through the Objective-C runtime, so this stays C.  */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

typedef struct objc_object *id;
typedef struct objc_selector *SEL;
typedef void (*IMP)(void);
extern id objc_getClass(const char *name);
extern SEL sel_registerName(const char *name);
extern IMP objc_msg_lookup(id receiver, SEL op);
extern void objc_exception_throw(id object) __attribute__((noreturn));

static id
make_string(const char *s)
{
  id cls = objc_getClass("NSString");
  SEL sel = sel_registerName("stringWithUTF8String:");
  return ((id (*)(id, SEL, const char *))objc_msg_lookup(cls, sel))(cls, sel, s);
}

static void __attribute__((noreturn))
throw_named(const char *name, const char *reason)
{
  id cls = objc_getClass("NSException");
  SEL sel = sel_registerName("exceptionWithName:reason:userInfo:");
  id e = ((id (*)(id, SEL, id, id, id))objc_msg_lookup(cls, sel))
    (cls, sel, make_string(name), make_string(reason), NULL);
  objc_exception_throw(e);
}

int
rename(const char *from, const char *to)
{
  const char *mode = getenv("GSP_RENAME");
  if (mode == NULL)
    return ((int (*)(const char *, const char *))dlsym(RTLD_NEXT, "rename"))(from, to);
  if (strcmp(mode, "raise") == 0)
    throw_named("NSMallocException", "raised by the test in rename");
  errno = EXDEV;
  return -1;
}
