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
#include "gsp_objc_selectors.h"
#include "gsp_objc_ranges.h"
#include "gsp_build_id.h"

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
  id obj = real ? GSP_REAL_CHECKED(real(cls, extra)) : NULL;
  tag_object(obj);
  return obj;
}

GSP_EXPORT id
objc_alloc(Class cls)
{
  NEXT(id, "objc_alloc", (Class));
  id obj = real ? GSP_REAL_CHECKED(real(cls)) : NULL;
  tag_object(obj);
  return obj;
}

GSP_EXPORT id
objc_allocWithZone(Class cls)
{
  NEXT(id, "objc_allocWithZone", (Class));
  id obj = real ? GSP_REAL_CHECKED(real(cls)) : NULL;
  tag_object(obj);
  return obj;
}

GSP_EXPORT id
objc_alloc_init(Class cls)
{
  NEXT(id, "objc_alloc_init", (Class));
  id obj = real ? GSP_REAL_CHECKED(real(cls)) : NULL;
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
  return GSP_REAL_CHECKED(real(obj));
}

GSP_EXPORT void
objc_release(id obj)
{
  NEXT(void, "objc_release", (id));
  record_refcount(obj, GSP_RC_RELEASE);
  GSP_REAL_CHECKED_VOID(real(obj));
}

GSP_EXPORT id
objc_autorelease(id obj)
{
  NEXT(id, "objc_autorelease", (id));
  record_refcount(obj, GSP_RC_AUTORELEASE);
  return GSP_REAL_CHECKED(real(obj));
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
    GSP_REAL_CHECKED_VOID(real(obj, sel));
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
   header that copies cleanly twice with agreeing fields and passes bounds.
   An image address alone does not validate a selector: before asking the
   runtime for a name, require an aligned entry in that image's compiler
   __objc_selectors table. Registered entries carry an index, not a name
   pointer. ELF metadata is cached per loaded image identity; unreadable or
   missing section tables withhold names with a diagnostic. Anything else ends the
   walk of that class and is counted, never guessed past.  Classes outside
   images (objc_allocateClassPair, which can also be disposed) are skipped.

   The image ranges are a snapshot, and a dlclose on another thread can
   unmap an image after it.  So image memory (class words, method lists,
   selector entries, names) is only ever copied with process_vm_readv, which
   fails with EFAULT on an unmapped page; a failed copy skips that class and
   is counted.  Before each class the dump compares the loader's epoch with
   the snapshot's and, on a change, stops: the next dump re-indexes and
   reads the classes that were left.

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
#define OBJC2_CLASS_SUPER_OFFSET 0x08   /* isa, super_class, name, */
#define OBJC2_CLASS_NAME_OFFSET 0x10    /* version, info */
#define OBJC2_CLASS_INFO_OFFSET 0x20
#define OBJC2_CLASS_FLAG_HIDDEN (1ul << 12)  /* objc_class_flag_hidden_class */
#define OBJC2_MAX_HIDDEN 8
#define OBJC2_CLASS_METHODS_OFFSET 0x38
#define OBJC2_MAX_METHODS 65536
#define OBJC2_MAX_LISTS 4096
_Static_assert(sizeof(void *) == 8, "the libobjc2 walk assumes LP64");
_Static_assert(sizeof(struct objc2_method) == 24, "objc_method layout");
_Static_assert(sizeof(struct objc2_method_list) == 24, "objc_method_list layout");

typedef struct selector_image
{
  struct selector_image *next;
  uintptr_t bias, phdr, selectors_lo, selectors_hi;
  uint8_t build_id[GSP_IMAGE_BUILD_ID_MAX];
  size_t build_id_size;
  uint64_t no_id_epoch, withheld, no_build_id;
  enum gsp_selector_table_status status;
  /* The SELECTOR_IMAGE record this image's SELECTOR_REFs name.  */
  uint64_t handle, load_generation;
  gsp_selector_span spans[GSP_SELECTOR_SPANS_MAX];
  uint32_t span_count;
  bool defined;
  char path[1024];
} selector_image;

static uint64_t next_selector_image_handle;

typedef gsp_objc_image_range image_range;
static selector_image *selector_images;
static bool copy_self(void *, const void *, size_t);

static image_range *ranges;
static size_t ranges_used, ranges_cap, range_hint, range_sorted_hint;
static uint64_t classes_skipped, classes_outside_images;
/* Dumps stopped because the loader's image set changed under them, and the
   classes the latest dump left unread for that reason. */
static uint64_t dumps_cut_short, classes_left_by_last_dump;
static bool readv_unavailable;

/* Loader callbacks and all selector discovery run only on the writer. */
static selector_image *
selector_image_for(const struct dl_phdr_info *info)
{
  uint8_t identifier[GSP_IMAGE_BUILD_ID_MAX];
  size_t identifier_size = 0;
  for (unsigned i = 0; i < info->dlpi_phnum && !identifier_size; i++)
    {
      const ElfW(Phdr) *note = &info->dlpi_phdr[i];
      if (note->p_type != PT_NOTE || note->p_memsz > 4096
          || note->p_vaddr > UINTPTR_MAX - info->dlpi_addr)
        continue;
      uintptr_t start = info->dlpi_addr + note->p_vaddr;
      bool readable = false;
      for (unsigned j = 0; j < info->dlpi_phnum; j++)
        {
          const ElfW(Phdr) *load = &info->dlpi_phdr[j];
          if (load->p_type == PT_LOAD && (load->p_flags & PF_R)
              && load->p_vaddr <= UINTPTR_MAX - info->dlpi_addr
              && gsp_note_range_within(start, note->p_memsz,
                   info->dlpi_addr + load->p_vaddr, load->p_memsz))
            readable = true;
        }
      uint8_t bytes[4096];
      if (readable && copy_self(bytes, (const void *)start, note->p_memsz))
        identifier_size = gsp_note_build_id(bytes, note->p_memsz,
          note->p_align == 8 ? 8 : 4, identifier, sizeof(identifier));
    }
  /* Without a build ID, any loader removal makes a reused address a new
     identity. Normal additions leave the cached image metadata alone. */
  uint64_t no_id_epoch = identifier_size ? 0 : info->dlpi_subs;
  for (selector_image *im = selector_images; im; im = im->next)
    if (im->bias == info->dlpi_addr && im->phdr == (uintptr_t)info->dlpi_phdr
        && im->build_id_size == identifier_size && im->no_id_epoch == no_id_epoch
        && (!identifier_size || memcmp(im->build_id, identifier, identifier_size) == 0))
      return im;
  selector_image *im = gsp_map(sizeof(*im));
  if (im == NULL)
    return NULL;
  im->bias = info->dlpi_addr;
  im->phdr = (uintptr_t)info->dlpi_phdr;
  im->handle = ++next_selector_image_handle;
  im->load_generation = info->dlpi_adds;
  for (unsigned j = 0; j < info->dlpi_phnum; j++)
    {
      const ElfW(Phdr) *load = &info->dlpi_phdr[j];
      if (load->p_type != PT_LOAD)
        continue;
      if (im->span_count == GSP_SELECTOR_SPANS_MAX)
        { im->span_count = 0; break; }   /* never a partial layout */
      im->spans[im->span_count++] = (gsp_selector_span){
        load->p_vaddr, load->p_memsz, load->p_flags, 0 };
    }
  im->build_id_size = identifier_size;
  im->no_id_epoch = no_id_epoch;
  if (identifier_size) memcpy(im->build_id, identifier, identifier_size);
  const char *path = info->dlpi_name[0] ? info->dlpi_name : "/proc/self/exe";
  size_t path_length = strnlen(path, sizeof(im->path));
  if (path_length < sizeof(im->path))
    {
      memcpy(im->path, path, path_length + 1);
      uint64_t address = 0, length = 0;
      im->status = selector_section(path, &address, &length, gsp_map, gsp_unmap);
      if (im->status == GSP_SELECTOR_FOUND)
        {
          bool mapped = false;
          if (address <= UINTPTR_MAX - im->bias)
            {
              uintptr_t start = im->bias + address;
              for (unsigned j = 0; j < info->dlpi_phnum; j++)
                {
                  const ElfW(Phdr) *load = &info->dlpi_phdr[j];
                  if (load->p_type == PT_LOAD && (load->p_flags & PF_R)
                      && load->p_vaddr <= UINTPTR_MAX - im->bias
                      && gsp_note_range_within(start, length,
                           im->bias + load->p_vaddr, load->p_memsz)
                      && length <= UINTPTR_MAX - start)
                    { im->selectors_lo = start; im->selectors_hi = start + length; mapped = true; }
                }
            }
          if (!mapped) im->status = GSP_SELECTOR_UNAVAILABLE;
        }
    }
  else
    memcpy(im->path, "<image path too long>", sizeof("<image path too long>"));
  im->next = selector_images;
  selector_images = im;
  return im;
}

static int
collect_ranges(struct dl_phdr_info *info, size_t size, void *opaque)
{
  (void)size; (void)opaque;
  selector_image *image = selector_image_for(info);
  return objc_append_image_ranges(info, image, &ranges, &ranges_used,
                                  &ranges_cap, gsp_map, gsp_unmap) ? 0 : 1;
}

/* The image segment holding [p, p + size), or NULL.  */
static const image_range *
image_range_of(uintptr_t p, size_t size)
{
  size_t index = objc_find_range(ranges, ranges_used, p, size,
                                 &range_hint, &range_sorted_hint);
  return index == SIZE_MAX ? NULL : &ranges[index];
}

static bool
in_image(const void *p, size_t size)
{
  return image_range_of((uintptr_t)p, size) != NULL;
}

static bool
in_readable_image(const void *p, size_t size)
{
  return objc_range_readable(image_range_of((uintptr_t)p, size));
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

/* Copies a bounded C string even when a read ends at a mapping boundary. */
static bool
copy_name(char *dest, const char *source, size_t capacity)
{
  size_t done = 0;
  while (done < capacity)
    {
      size_t bytes = capacity - done;
      if (bytes > 64) bytes = 64;
      struct iovec to = { dest + done, bytes };
      struct iovec from = { (void *)((uintptr_t)source + done), bytes };
      if ((uintptr_t)source > UINTPTR_MAX - done)
        return false;
      ssize_t n = process_vm_readv(getpid(), &to, 1, &from, 1, 0);
      if (n < 0 && errno == EINTR) continue;
      if (n <= 0) return false;
      if (memchr(dest + done, 0, (size_t)n)) return true;
      done += (size_t)n;
    }
  return false;
}

static bool
was_dumped(uint64_t imp)
{
  if (!dumped_cap) return false;
  uint64_t j = (imp * 0x9E3779B97F4A7C15ull >> 20) & (dumped_cap - 1);
  while (dumped[j])
    {
      if (dumped[j] == imp) return true;
      j = (j + 1) & (dumped_cap - 1);
    }
  return false;
}

/* An image string is bounded by the same loaded segment snapshot as its
   compiler metadata.  It is copied, not read: the image may have been
   unloaded since the snapshot.  A NULL dest only checks the string. */
static bool
image_name(char *dest, const char *source, size_t capacity, bool allow_heap)
{
  char scratch[1024];
  if (dest == NULL)
    {
      dest = scratch;
      if (capacity > sizeof(scratch)) capacity = sizeof(scratch);
    }
  const image_range *range = image_range_of((uintptr_t)source, 1);
  if (range == NULL)
    return allow_heap && source && copy_name(dest, source, capacity);
  if (!objc_range_readable(range)) return false;
  size_t limit = range->hi - (uintptr_t)source;
  if (limit > capacity) limit = capacity;
  return copy_name(dest, source, limit);
}

/* The image's SELECTOR_IMAGE record, once, before its first reference.  */
static void
define_selector_image(selector_image *im)
{
  if (im->defined)
    return;
  struct
  {
    gsp_selector_image_payload head;
    gsp_selector_span spans[GSP_SELECTOR_SPANS_MAX];
  } d;
  memset(&d, 0, sizeof(d));
  d.head.schema = GSP_SELECTOR_SCHEMA;
  d.head.payload_bytes = (uint32_t)(sizeof(d.head) + im->span_count * sizeof(gsp_selector_span));
  d.head.image = im->handle;
  d.head.load_generation = im->load_generation;
  d.head.load_bias = im->bias;
  d.head.selectors_vaddr = im->selectors_lo - im->bias;
  d.head.selectors_bytes = im->selectors_hi - im->selectors_lo;
#if defined(__x86_64__)
  d.head.machine = 62;    /* EM_X86_64 */
#elif defined(__aarch64__)
  d.head.machine = 183;   /* EM_AARCH64 */
#endif
  d.head.build_id_length = (uint16_t)im->build_id_size;
  d.head.span_count = im->span_count;
  memcpy(d.head.build_id, im->build_id, im->build_id_size);
  memcpy(d.spans, im->spans, im->span_count * sizeof(gsp_selector_span));
  gsp_writer_emit(GSP_REC_SELECTOR_IMAGE, 0, gsp_now(), 0, &d, d.head.payload_bytes,
                  NULL, 0);
  im->defined = true;
}

/* A compiled method is named by its selector entry's place in its image,
   never by asking the runtime: libobjc2's sel_getName reads its selector
   vector after unlocking it, and a dump racing the vector's growth could
   fault (B5).  The entry must be an aligned slot of the image's compiler
   __objc_selectors table; the recorder reads the name from the image file.  */
static bool
emit_selector_reference(char prefix, const char *cname, void *selector, void *imp)
{
  const image_range *range = image_range_of((uintptr_t)selector, 16);
  selector_image *im = range ? range->image : NULL;
  if (im && (im->status == GSP_SELECTOR_UNAVAILABLE
             || (im->status == GSP_SELECTOR_FOUND
                 && (!im->build_id_size || !im->span_count))))
    {
      if (mark_dumped((uint64_t)(uintptr_t)imp))
        {
          if (im->status == GSP_SELECTOR_UNAVAILABLE) im->withheld++;
          else im->no_build_id++;
        }
      return false;
    }
  uintptr_t p = (uintptr_t)selector;
  if (!objc_range_readable(range) || im == NULL || im->status != GSP_SELECTOR_FOUND
      || p < im->selectors_lo || p >= im->selectors_hi
      || im->selectors_hi - p < 16 || (p - im->selectors_lo) % 16)
    return false;
  if (!mark_dumped((uint64_t)(uintptr_t)imp))
    return true;
  define_selector_image(im);
  gsp_selector_ref_payload r;
  memset(&r, 0, sizeof(r));
  r.schema = GSP_SELECTOR_SCHEMA;
  r.payload_bytes = sizeof(r);
  r.imp = (uint64_t)(uintptr_t)imp;
  r.image = im->handle;
  r.selector_offset = p - im->bias;
  r.class_name = cname ? gsp_intern_string(cname) : 0;
  r.prefix = (uint8_t)prefix;
  gsp_writer_emit(GSP_REC_SELECTOR_REF, 0, gsp_now(), 0, &r, sizeof(r), NULL, 0);
  return true;
}

static void
emit_named_method(char prefix, const char *cname, void *imp, const char *selector_name)
{
  char name[1024];

  if (!mark_dumped((uint64_t)(uintptr_t)imp))
    return;
  int n = snprintf(name, sizeof(name), "%c[%s %s]", prefix,
                   cname ? cname : "?", selector_name);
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
  if (!in_readable_image(cls, OBJC2_CLASS_METHODS_OFFSET + sizeof(void *)))
    {
      classes_outside_images++;
      return;
    }
  /* class_getName would read the class directly; copy its name instead. */
  char cname_buffer[512];
  const char *cname = NULL, *name_pointer = NULL;
  if (copy_self(&name_pointer, (char *)cls + OBJC2_CLASS_NAME_OFFSET,
                sizeof(name_pointer))
      && image_name(cname_buffer, name_pointer, sizeof(cname_buffer), true))
    cname = cname_buffer;
  /* The head is copied twice and must agree, then an acquire fence pairs
     with the runtime's release store of a new list, as the atomic load
     did: a torn or moving word fails here or in the checks below.  */
  struct objc2_method_list *list, *list_again;
  if (!copy_self(&list, (char *)cls + OBJC2_CLASS_METHODS_OFFSET, sizeof(list))
      || !copy_self(&list_again, (char *)cls + OBJC2_CLASS_METHODS_OFFSET,
                    sizeof(list_again))
      || list != list_again)
    goto skip;
  __atomic_thread_fence(__ATOMIC_ACQUIRE);

  bool rejected = false;
  for (int lists = 0; list != NULL; lists++)
    {
      struct objc2_method_list h;
      if (lists == OBJC2_MAX_LISTS)
        goto skip;
      const image_range *list_range = image_range_of((uintptr_t)list, sizeof(h));
      if (list_range == NULL)
        {
          /* Added at run time (class_addMethod): follow `next` only.  */
          if (!copy_self(&h, list, sizeof(h)) || !list_header_ok(&h))
            goto skip;
          struct objc2_method_list again;
          if (!copy_self(&again, list, sizeof(again)) || again.next != h.next
              || again.count != h.count || again.size != h.size)
            goto skip;
          list = h.next;
          continue;
        }
      if (!objc_range_readable(list_range) || !copy_self(&h, list, sizeof(h)))
        goto skip;
      if (!list_header_ok(&h)
          || !in_readable_image(list, sizeof(h) + (size_t)h.count * h.size))
        goto skip;
      const struct objc2_method *m = (const void *)(list + 1);
      struct objc2_method chunk[64];
      for (int i = 0; i < h.count; i++)
        {
          if (i % 64 == 0)
            {
              size_t n = (size_t)(h.count - i) < 64 ? (size_t)(h.count - i) : 64;
              if (!copy_self(chunk, m + i, n * sizeof(*chunk)))
                goto skip;
            }
          struct objc2_method method = chunk[i % 64];
          const image_range *code = image_range_of((uintptr_t)method.imp, 1);
          /* A compiled method's IMP is code and its selector was
             registered when the image loaded.  */
          if (code == NULL || !code->exec || !in_image(method.selector, 16))
            continue;
          if (was_dumped((uint64_t)(uintptr_t)method.imp))
            continue;
          if (!emit_selector_reference(prefix, cname, method.selector, method.imp))
            rejected = true;
        }
      list = h.next;
    }
  if (rejected) classes_skipped++;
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
      emit_named_method(prefix, cname, imp, p_sel_getName(sel));
    }
  free(list);
}

static gsp_objc_loader_epoch range_epoch;
static bool range_epoch_valid;

/* Rebuild and sort only when the loader's image set changed, not for each
   class update, final dump, or address query. Failed collections are retried
   on a later dump rather than cached as a complete image set. */
static void
refresh_objc_ranges(void)
{
  gsp_objc_loader_epoch epoch = objc_loader_epoch_now();
  if (range_epoch_valid && objc_loader_epoch_equal(epoch, range_epoch))
    return;
  ranges_used = 0;
  int result = dl_iterate_phdr(collect_ranges, NULL);
  objc_sort_ranges(ranges, ranges_used, &range_hint, &range_sorted_hint);
  range_epoch = epoch;
  range_epoch_valid = result == 0 && ranges_used != 0;
}

/* The metaclass, as libobjc2's object_getClass finds it, but from copies:
   start at the class's isa and, while that class carries the hidden-class
   flag (associated objects on the class object insert one), step to its
   super_class.  Only a metaclass inside a loaded image is returned; a
   failed copy or a chain longer than OBJC2_MAX_HIDDEN gives NULL.  */
static Class
objc2_metaclass(Class cls)
{
  Class isa = NULL;
  if (!copy_self(&isa, cls, sizeof(isa)))
    return NULL;
  for (int step = 0; isa != NULL; step++)
    {
      unsigned long info;
      if (step > OBJC2_MAX_HIDDEN
          || !copy_self(&info, (char *)isa + OBJC2_CLASS_INFO_OFFSET, sizeof(info)))
        return NULL;
      if (!(info & OBJC2_CLASS_FLAG_HIDDEN))
        break;
      if (!copy_self(&isa, (char *)isa + OBJC2_CLASS_SUPER_OFFSET, sizeof(isa)))
        return NULL;
    }
  return in_readable_image(isa, OBJC2_CLASS_METHODS_OFFSET + sizeof(void *))
    ? isa : NULL;
}

void
gsp_objc_dump_methods(void)
{
  int count;
  Class *classes;
  size_t bytes;

  classes_left_by_last_dump = 0;
  if (dlsym(RTLD_DEFAULT, "objc_getClassList") == NULL || !resolve_runtime())
    return;
  /* __objc_load is libobjc2's loader for the gnustep-2.x ABI.  */
  bool objc2 = dlsym(RTLD_DEFAULT, "__objc_load") != NULL;
  if (objc2)
    {
      refresh_objc_ranges();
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
          /* A dlopen or dlclose since the snapshot: stop, and let the next
             dump (the final one at the latest) re-index and finish.  */
          if (!objc_loader_epoch_equal(objc_loader_epoch_now(), range_epoch))
            {
              dumps_cut_short++;
              classes_left_by_last_dump = (uint64_t)(count - i);
              break;
            }
          if (!in_readable_image(classes[i], OBJC2_CLASS_METHODS_OFFSET + sizeof(void *)))
            {
              classes_outside_images++;
              continue;
            }
          dump_class_objc2(classes[i], '-');
          Class meta = objc2_metaclass(classes[i]);
          if (meta)
            dump_class_objc2(meta, '+');
          else
            classes_outside_images++;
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
  for (selector_image *im = selector_images; im; im = im->next)
    if (im->withheld)
      {
        char unavailable[1280];
        int n = snprintf(unavailable, sizeof(unavailable),
          "%llu method names withheld: selector table unavailable for %s",
          (unsigned long long)im->withheld, im->path);
        if (n > 0)
          gsp_writer_emit(GSP_REC_DIAGNOSTIC, GSP_DIAGNOSTIC_METHOD_DUMP_PARTIAL,
            gsp_now(), 0, unavailable, strnlen(unavailable, sizeof(unavailable) - 1) + 1, NULL, 0);
      }
  for (selector_image *im = selector_images; im; im = im->next)
    if (im->no_build_id)
      {
        char unidentified[1280];
        int n = snprintf(unidentified, sizeof(unidentified),
          "%llu method names withheld: no build ID or load layout to identify %s",
          (unsigned long long)im->no_build_id, im->path);
        if (n > 0)
          gsp_writer_emit(GSP_REC_DIAGNOSTIC, GSP_DIAGNOSTIC_METHOD_DUMP_PARTIAL,
            gsp_now(), 0, unidentified, strnlen(unidentified, sizeof(unidentified) - 1) + 1, NULL, 0);
      }
  if (classes_left_by_last_dump)
    {
      char cut[256];
      int n = snprintf(cut, sizeof(cut),
        "Method names: a library was loaded or unloaded during the final "
        "method dump; %llu classes were not read (%llu dumps cut short).",
        (unsigned long long)classes_left_by_last_dump,
        (unsigned long long)dumps_cut_short);
      if (n > 0)
        gsp_writer_emit(GSP_REC_DIAGNOSTIC, GSP_DIAGNOSTIC_METHOD_DUMP_PARTIAL,
          gsp_now(), 0, cut, strnlen(cut, sizeof(cut) - 1) + 1, NULL, 0);
    }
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
