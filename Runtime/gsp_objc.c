/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* gsp_objc.c - Objective-C awareness without linking libobjc.

   - Instance allocation: class_createInstance and the objc_alloc family are
     interposed so allocations can be labelled with their class
     (OBJC_TAG records), as Apple Instruments' Allocations does.
   - Reference counting history: objc_retain/objc_release/objc_autorelease
     are interposed when GSP_REFCOUNTS is set.
   - Zombies: GNUstep's GSLogZombie is interposed to record the message
     sent to a deallocated object (NSZombieEnabled=YES must be set too).
   - Symbolication: GNUstep libraries are usually stripped, so the writer
     dumps compiled method implementation addresses with their
     "-[Class selector]" names (METHOD records): when the class list grows,
     and at the end of a recording.

   Every runtime function is looked up with dlsym, so processes that do not
   use Objective-C are unaffected and the agent has no libobjc dependency.  */

#include "gsp_internal.h"

#include <dlfcn.h>
#include <errno.h>
#include <link.h>
#include <unistd.h>
#include <sys/uio.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef void *id;
typedef void *Class;
typedef void *SEL;
typedef void *Method;
typedef void *IMP;

static const char *(*p_class_getName)(Class);
static Class (*p_object_getClass)(id);
static const char *(*p_sel_getName)(SEL);
static int (*p_objc_getClassList)(Class *, int);
static Method *(*p_class_copyMethodList)(Class, unsigned *);
static SEL (*p_method_getName)(Method);
static IMP (*p_method_getImplementation)(Method);
static bool resolved;

static bool
resolve_runtime(void)
{
  if (resolved)
    return true;
  p_class_getName = dlsym(RTLD_DEFAULT, "class_getName");
  p_object_getClass = dlsym(RTLD_DEFAULT, "object_getClass");
  p_sel_getName = dlsym(RTLD_DEFAULT, "sel_getName");
  p_objc_getClassList = dlsym(RTLD_DEFAULT, "objc_getClassList");
  p_class_copyMethodList = dlsym(RTLD_DEFAULT, "class_copyMethodList");
  p_method_getName = dlsym(RTLD_DEFAULT, "method_getName");
  p_method_getImplementation = dlsym(RTLD_DEFAULT, "method_getImplementation");
  resolved = p_class_getName && p_object_getClass && p_sel_getName
    && p_objc_getClassList && p_class_copyMethodList && p_method_getName
    && p_method_getImplementation;
  return resolved;
}

/* IMPs already written, so periodic dumps only emit new methods.  */
static uint64_t *dumped;
static uint64_t dumped_cap, dumped_used;
static int last_class_count = -1;
static uint64_t next_poll;

static bool
mark_dumped(uint64_t imp)
{
  if ((dumped_used + 1) * 2 > dumped_cap)
    {
      uint64_t ncap = dumped_cap ? dumped_cap * 2 : 65536;
      uint64_t *n = gsp_map(ncap * 8);
      if (n == NULL)
        return true;
      for (uint64_t i = 0; i < dumped_cap; i++)
        if (dumped[i])
          {
            uint64_t j = (dumped[i] * 0x9E3779B97F4A7C15ull >> 20) & (ncap - 1);
            while (n[j])
              j = (j + 1) & (ncap - 1);
            n[j] = dumped[i];
          }
      if (dumped)
        gsp_unmap(dumped, dumped_cap * 8);
      dumped = n;
      dumped_cap = ncap;
    }
  uint64_t j = (imp * 0x9E3779B97F4A7C15ull >> 20) & (dumped_cap - 1);
  while (dumped[j])
    {
      if (dumped[j] == imp)
        return false;
      j = (j + 1) & (dumped_cap - 1);
    }
  dumped[j] = imp;
  dumped_used++;
  return true;
}

/* Writer thread, every tick: dump new methods about once a second when
   the class list grew (new bundles, lazily registered classes).  */
void
gsp_objc_poll(void)
{
  uint64_t now = gsp_now();
  if (now < next_poll)
    return;
  next_poll = now + 1000000000ull;
  if (dlsym(RTLD_DEFAULT, "objc_getClassList") == NULL || !resolve_runtime())
    return;
  int count = p_objc_getClassList(NULL, 0);
  if (count != last_class_count)
    {
      last_class_count = count;
      gsp_objc_dump_methods();
    }
}

/* ------------------------------------------------------------------ */
/* allocation tagging                                                  */

static void
tag_object(id obj)
{
  gsp_thread *t;
  Class cls;

  if (obj == NULL || !atomic_load_explicit(&gsp_alloc_on, memory_order_relaxed)
      || gsp_in_agent)
    return;
  gsp_in_agent++;
  if (resolve_runtime() && (t = gsp_thread_current()) != NULL)
    {
      cls = p_object_getClass(obj);
      if (cls != NULL)
        {
          gsp_tag_payload p;
          p.address = (uint64_t)(uintptr_t)obj;
          p.class_name = gsp_intern_string(p_class_getName(cls));
          p.stack = 0;
          gsp_emit_normal(t, GSP_REC_OBJC_TAG, 0, 0, gsp_now(),
                          &p, sizeof(p), NULL, 0);
          gsp_alloc_tag(obj, p.class_name);
        }
    }
  gsp_in_agent--;
}

#define NEXT(type, name, args)                                   \
  static type (*real) args;                                      \
  if (real == NULL)                                              \
    real = (type (*) args)dlsym(RTLD_NEXT, name)

GSP_EXPORT id
class_createInstance(Class cls, size_t extra)
{
  NEXT(id, "class_createInstance", (Class, size_t));
  id obj = real ? real(cls, extra) : NULL;
  tag_object(obj);
  return obj;
}

GSP_EXPORT id
objc_alloc(Class cls)
{
  NEXT(id, "objc_alloc", (Class));
  id obj = real ? real(cls) : NULL;
  tag_object(obj);
  return obj;
}

GSP_EXPORT id
objc_allocWithZone(Class cls)
{
  NEXT(id, "objc_allocWithZone", (Class));
  id obj = real ? real(cls) : NULL;
  tag_object(obj);
  return obj;
}

GSP_EXPORT id
objc_alloc_init(Class cls)
{
  NEXT(id, "objc_alloc_init", (Class));
  id obj = real ? real(cls) : NULL;
  tag_object(obj);
  return obj;
}

/* ------------------------------------------------------------------ */
/* reference counting history                                          */

static void
record_refcount(id obj, int kind)
{
  gsp_thread *t;

  if (obj == NULL || !gsp_cfg.refcounts || gsp_in_agent
      || !atomic_load_explicit(&gsp_alloc_on, memory_order_relaxed))
    return;
  /* Small objects (tagged pointers) are not allocations.  */
  if (((uintptr_t)obj & 7) != 0)
    return;
  gsp_in_agent++;
  t = gsp_thread_current();
  if (t != NULL)
    {
      gsp_refcount_payload p;
      p.address = (uint64_t)(uintptr_t)obj;
      p.stack = gsp_current_stack_id(t);
      p.refcount = -1;
      gsp_emit_normal(t, GSP_REC_REFCOUNT, (uint32_t)kind, 0, gsp_now(),
                      &p, sizeof(p), NULL, 0);
    }
  gsp_in_agent--;
}

GSP_EXPORT id
objc_retain(id obj)
{
  NEXT(id, "objc_retain", (id));
  record_refcount(obj, GSP_RC_RETAIN);
  return real(obj);
}

GSP_EXPORT void
objc_release(id obj)
{
  NEXT(void, "objc_release", (id));
  record_refcount(obj, GSP_RC_RELEASE);
  real(obj);
}

GSP_EXPORT id
objc_autorelease(id obj)
{
  NEXT(id, "objc_autorelease", (id));
  record_refcount(obj, GSP_RC_AUTORELEASE);
  return real(obj);
}

/* ------------------------------------------------------------------ */
/* zombies                                                             */

GSP_EXPORT void
GSLogZombie(id obj, SEL sel)
{
  NEXT(void, "GSLogZombie", (id, SEL));
  if (atomic_load(&gsp_recording) && !gsp_in_agent && gsp_sanitizer_runtime() == NULL)
    {
      gsp_in_agent++;
      gsp_thread *t = gsp_thread_current();
      if (t != NULL && resolve_runtime())
        {
          gsp_zombie_payload p;
          memset(&p, 0, sizeof(p));
          p.address = (uint64_t)(uintptr_t)obj;
          p.selector = sel ? gsp_intern_string(p_sel_getName(sel)) : 0;
          p.stack = gsp_current_stack_id(t);
          gsp_emit_normal(t, GSP_REC_ZOMBIE, 0, 0, gsp_now(),
                          &p, sizeof(p), NULL, 0);
          /* Make sure it reaches the file: zombie messages often abort.  */
          gsp_writer_wake();
          struct timespec ts = { 0, 5000000 };
          nanosleep(&ts, NULL);
        }
      gsp_in_agent--;
    }
  if (real)
    real(obj, sel);
}

/* ------------------------------------------------------------------ */
/* method table dump (writer thread)                                   */

/* The writer reads method tables while the app runs, and libobjc2 gives
   readers no lock.  Its class_addMethod (GNUstep's behaviours call it from
   +initialize on any thread) links a malloc'd list into cls->methods before
   it fills in count, selector and IMP, and class_copyMethodList counts and
   then copies in two unlocked passes.  Reading such a list through the
   runtime gave stale heap words as a method, and sel_getName then crashed.

   So on libobjc2 the agent walks cls->methods itself and names only methods
   in lists that live inside a loaded image (what the compiler emitted; the
   loader registers their selectors and links them under its lock before the
   class is visible).  Heap lists are only stepped over: their header is
   copied with process_vm_readv, which fails with EFAULT instead of faulting,
   and their methods are not named.  On a weakly ordered CPU (aarch64) the
   writer can see a new head list before that list's `next` store, so every
   `next` is checked before it is followed: NULL, inside an image, or a heap
   header that copies cleanly and passes the bounds.  Anything else ends the
   walk of that class and is counted, never guessed past.  Classes outside
   images (objc_allocateClassPair, which can also be disposed) are skipped.

   Other runtimes (GCC's libobjc takes its runtime lock in class_addMethod
   and class_copyMethodList) keep the runtime-function path.  */

/* The gnustep-2.x ABI (libobjc2 class.h, method.h): the compiler emits these
   structures, so their layout is fixed for the ABI.  */
struct objc2_method { void *imp; void *selector; const char *types; };
struct objc2_method_list
{
  struct objc2_method_list *next;
  int count;
  size_t size;
  /* struct objc2_method methods[count], each `size` bytes */
};
#define OBJC2_CLASS_METHODS_OFFSET 0x38
#define OBJC2_MAX_METHODS 65536
#define OBJC2_MAX_LISTS 4096
_Static_assert(sizeof(void *) == 8, "the libobjc2 walk assumes LP64");
_Static_assert(sizeof(struct objc2_method) == 24, "objc_method layout");
_Static_assert(sizeof(struct objc2_method_list) == 24, "objc_method_list layout");

typedef struct { uintptr_t lo, hi; bool exec; } image_range;
static image_range *ranges;
static size_t ranges_used, ranges_cap, range_hint;
static uint64_t classes_skipped, classes_outside_images;
static bool readv_unavailable;

static int
collect_ranges(struct dl_phdr_info *info, size_t size, void *opaque)
{
  (void)size; (void)opaque;
  for (int i = 0; i < info->dlpi_phnum; i++)
    {
      const ElfW(Phdr) *ph = &info->dlpi_phdr[i];
      if (ph->p_type != PT_LOAD || ph->p_memsz == 0)
        continue;
      if (ranges_used == ranges_cap)
        {
          size_t ncap = ranges_cap ? ranges_cap * 2 : 256;
          image_range *n = gsp_map(ncap * sizeof(*n));
          if (n == NULL)
            return 1;
          if (ranges)
            {
              memcpy(n, ranges, ranges_used * sizeof(*n));
              gsp_unmap(ranges, ranges_cap * sizeof(*n));
            }
          ranges = n;
          ranges_cap = ncap;
        }
      uintptr_t lo = info->dlpi_addr + ph->p_vaddr;
      ranges[ranges_used++] = (image_range){ lo, lo + ph->p_memsz,
                                             (ph->p_flags & PF_X) != 0 };
    }
  return 0;
}

/* The image segment holding [p, p + size), or NULL.  */
static const image_range *
image_range_of(uintptr_t p, size_t size)
{
  if (ranges_used == 0)
    return NULL;
  for (size_t k = 0; k < ranges_used; k++)
    {
      const image_range *r = &ranges[(range_hint + k) % ranges_used];
      if (p >= r->lo && p < r->hi && size <= r->hi - p)
        {
          range_hint = (size_t)(r - ranges);
          return r;
        }
    }
  return NULL;
}

static bool
in_image(const void *p, size_t size)
{
  return image_range_of((uintptr_t)p, size) != NULL;
}

static bool
copy_self(void *dest, const void *source, size_t size)
{
  struct iovec to = { dest, size }, from = { (void *)source, size };
  ssize_t got = process_vm_readv(getpid(), &to, 1, &from, 1, 0);
  if (got < 0 && (errno == EPERM || errno == EACCES || errno == ENOSYS))
    readv_unavailable = true;
  return got == (ssize_t)size;
}

static bool
list_header_ok(const struct objc2_method_list *h)
{
  return h->size == sizeof(struct objc2_method)
    && h->count >= 0 && h->count <= OBJC2_MAX_METHODS;
}

static void
emit_method(char prefix, const char *cname, void *imp, void *sel)
{
  char name[1024];

  if (!mark_dumped((uint64_t)(uintptr_t)imp))
    return;
  int n = snprintf(name, sizeof(name), "%c[%s %s]", prefix,
                   cname ? cname : "?", p_sel_getName(sel));
  if (n < 0)
    return;
  if ((size_t)n >= sizeof(name))
    n = sizeof(name) - 1;
  gsp_method_payload p = { (uint64_t)(uintptr_t)imp };
  gsp_writer_emit(GSP_REC_METHOD, 0, gsp_now(), 0, &p, sizeof(p),
                  name, (size_t)n + 1);
}

static void
dump_class_objc2(Class cls, char prefix)
{
  if (!in_image(cls, OBJC2_CLASS_METHODS_OFFSET + sizeof(void *)))
    {
      classes_outside_images++;
      return;
    }
  const char *cname = p_class_getName(cls);
  struct objc2_method_list *list = __atomic_load_n(
    (struct objc2_method_list **)((char *)cls + OBJC2_CLASS_METHODS_OFFSET),
    __ATOMIC_ACQUIRE);

  for (int lists = 0; list != NULL; lists++)
    {
      struct objc2_method_list h;
      if (lists == OBJC2_MAX_LISTS)
        goto skip;
      if (!in_image(list, sizeof(h)))
        {
          /* Added at run time (class_addMethod): follow `next` only.  */
          if (!copy_self(&h, list, sizeof(h)) || !list_header_ok(&h))
            goto skip;
          list = h.next;
          continue;
        }
      h = *list;
      if (!list_header_ok(&h)
          || !in_image(list, sizeof(h) + (size_t)h.count * h.size))
        goto skip;
      const struct objc2_method *m = (const void *)(list + 1);
      for (int i = 0; i < h.count; i++)
        {
          const image_range *code = image_range_of((uintptr_t)m[i].imp, 1);
          /* A compiled method's IMP is code and its selector was
             registered when the image loaded.  */
          if (code == NULL || !code->exec || !in_image(m[i].selector, 8))
            continue;
          emit_method(prefix, cname, m[i].imp, m[i].selector);
        }
      list = h.next;
    }
  return;
skip:
  classes_skipped++;
}

static void
dump_class(Class cls, char prefix)
{
  unsigned count = 0;
  Method *list = p_class_copyMethodList(cls, &count);
  const char *cname = p_class_getName(cls);

  if (list == NULL)
    return;
  for (unsigned i = 0; i < count; i++)
    {
      IMP imp = p_method_getImplementation(list[i]);
      SEL sel = p_method_getName(list[i]);
      if (imp == NULL || sel == NULL)
        continue;
      emit_method(prefix, cname, imp, sel);
    }
  free(list);
}

void
gsp_objc_dump_methods(void)
{
  int count;
  Class *classes;
  size_t bytes;

  if (dlsym(RTLD_DEFAULT, "objc_getClassList") == NULL || !resolve_runtime())
    return;
  /* __objc_load is libobjc2's loader for the gnustep-2.x ABI.  */
  bool objc2 = dlsym(RTLD_DEFAULT, "__objc_load") != NULL;
  if (objc2)
    {
      ranges_used = 0;
      dl_iterate_phdr(collect_ranges, NULL);
    }
  count = p_objc_getClassList(NULL, 0);
  if (count <= 0)
    return;
  /* Ask for exactly `count`: libobjc2 2.x frees its enumerator twice when
     the buffer is larger than the class table.  */
  bytes = sizeof(Class) * (size_t)count;
  classes = gsp_map(bytes);
  if (classes == NULL)
    return;
  count = p_objc_getClassList(classes, count);
  for (int i = 0; i < count; i++)
    {
      if (objc2)
        {
          if (!in_image(classes[i], OBJC2_CLASS_METHODS_OFFSET + sizeof(void *)))
            {
              classes_outside_images++;
              continue;
            }
          dump_class_objc2(classes[i], '-');
          Class meta = p_object_getClass(classes[i]);
          if (meta)
            dump_class_objc2(meta, '+');
          continue;
        }
      dump_class(classes[i], '-');
      Class meta = p_object_getClass(classes[i]);
      if (meta)
        dump_class(meta, '+');
    }
  gsp_unmap(classes, bytes);
}

/* Writer, once at the end: say when method names may be missing.  */
void
gsp_objc_emit_stats(void)
{
  if (classes_skipped == 0)
    return;
  char message[256];
  snprintf(message, sizeof(message),
           "Method names: %llu class method tables changed while they were "
           "read and were skipped%s; their methods may show as addresses.",
           (unsigned long long)classes_skipped,
           readv_unavailable ? " (process_vm_readv is not permitted)" : "");
  gsp_writer_emit(GSP_REC_DIAGNOSTIC, GSP_DIAGNOSTIC_METHOD_DUMP_PARTIAL,
                  gsp_now(), 0, message, strlen(message) + 1, NULL, 0);
}
