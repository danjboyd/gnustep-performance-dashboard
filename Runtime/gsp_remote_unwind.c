/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* The remote AS never delegates to local libunwind accessors. ELF headers are
   enumerated under the loader lock. Table and CFI bytes, instruction probes
   and target stack words all go through bounded process_vm_readv. The writer
   owns a numeric catalog (no borrowed loader pointers); unload/reload epochs
   invalidate both in-flight walks and the caller's generation-keyed cache.

   Uses the optional exported dwarf_search_unwind_table bridge, with the
   libunwind x86_64 SONAME8 remote-table ABI. Missing exports fail closed.
   Only the common GNU .eh_frame_hdr v1 encodings are supported. JIT,
   .debug_frame and unsupported formats use the partial-leaf fallback. */
#include "gsp_remote_unwind.h"
#include <dlfcn.h>
#include <errno.h>
#include <link.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/uio.h>
#include <unistd.h>

#if defined(__x86_64__)
#define REMOTE_REGS 17
#define RANGES 4096
#define TABLES 1024
#define NOINFO (-10)
/* ABI declarations used through dlsym only. These mirror the stable public
   remote-table/accessor prefix, not libunwind's private address-space layout.
   Never dereference a libunwind-owned cursor or address-space object. */
typedef struct remote_di
{
  void *next, *prev;
  uint64_t start, end, gp;
  int32_t format, pad;
  uint64_t load_offset;
  union { struct { uint64_t name, base, length, data; } table; uint64_t room[16]; } u;
} remote_di;
typedef struct remote_accessors
{
  int (*find)(void *, uint64_t, void *, int, void *);
  void (*put)(void *, void *, void *);
  int (*dynamic)(void *, uint64_t *, void *);
  int (*memory)(void *, uint64_t, uint64_t *, int, void *);
  int (*reg)(void *, int, uint64_t *, int, void *);
  int (*fpreg)(void *, int, void *, int, void *);
  void *resume, *name, *elf_name, *ip_range, *pauth;
  void *zero_padding[21]; /* 32 slots: optional appended ABI fields are NULL. */
} remote_accessors;
typedef struct { uintptr_t lo, hi; } remote_range;
typedef struct
{
  const uint64_t *regs;
  uintptr_t lo, hi;
  uint64_t epoch;
  bool fault;
  unsigned reads;
  uintptr_t probe_address;
  bool layout_probe;
} walk_context;
static remote_range ranges[RANGES];
static remote_di tables[TABLES];
static unsigned range_count, table_count;
static bool overflow, catalog_valid;
static uint64_t image_epoch, image_adds, image_subs;
static void *address_space;
static bool init_done, ready;
static int init_error;
static const char *init_reason = "not-initialized";
#ifdef GSP_REMOTE_TEST
unsigned gsp_remote_test_failure;
#endif
_Static_assert(sizeof(remote_accessors) == 32 * sizeof(void *), "32 padded callback slots required");
static unsigned remote_walk(const uint64_t [17], uintptr_t, uintptr_t, uint64_t, uint64_t *, unsigned, bool, unsigned *);
int (*gsp_remote_capture)(ucontext_t *);
static int (*start_cursor)(void *, void *, void *);
static int (*step_cursor)(void *);
static int (*get_register)(void *, int, uint64_t *);
static void (*flush_cache)(void *, uint64_t, uint64_t);
static int (*search_table)(void *, uint64_t, remote_di *, void *, int, void *);

static bool
inside(uintptr_t p, size_t size, uintptr_t lo, uintptr_t hi)
{
  return p >= lo && p <= hi && size <= hi - p;
}

static bool
copy_bytes(void *dest, uintptr_t source, size_t size)
{
  struct iovec to = { dest, size }, from = { (void *)source, size };
  return process_vm_readv(getpid(), &to, 1, &from, 1, 0) == (ssize_t)size;
}

static bool
readable(uintptr_t p, size_t size)
{
  for (unsigned i = 0; i < range_count; i++)
    if (inside(p, size, ranges[i].lo, ranges[i].hi)) return true;
  return false;
}

static int
catalog(struct dl_phdr_info *image, size_t size, void *arg)
{
  (void)size; (void)arg;
  image_adds = image->dlpi_adds; image_subs = image->dlpi_subs;
  uintptr_t header = 0; size_t header_size = 0;
  uint64_t gp = 0;
  for (unsigned j = 0; j < image->dlpi_phnum; j++)
    {
      const ElfW(Phdr) *ph = &image->dlpi_phdr[j];
      uintptr_t p = image->dlpi_addr + ph->p_vaddr;
      if (p < image->dlpi_addr || ph->p_memsz > UINTPTR_MAX - p)
        { overflow = true; return 1; }
      if (ph->p_type == PT_LOAD && (ph->p_flags & PF_R) && ph->p_memsz)
        {
          if (range_count == RANGES) { overflow = true; return 1; }
          uintptr_t page = (uintptr_t)sysconf(_SC_PAGESIZE);
          uintptr_t end = p + ph->p_memsz;
          if (!page || end > UINTPTR_MAX - (page - 1)) { overflow = true; return 1; }
          ranges[range_count++] = (remote_range){ p & ~(page - 1), (end + page - 1) & ~(page - 1) };
        }
      if (ph->p_type == PT_GNU_EH_FRAME)
        { header = p; header_size = ph->p_memsz; }
    }
  if (!header || header_size < 12 || !readable(header, header_size)) return 0;
  uint8_t prefix[12];
  if (!copy_bytes(prefix, header, sizeof(prefix)) || prefix[0] != 1
      || prefix[1] != 0x1b || prefix[2] != 0x03 || prefix[3] != 0x3b)
    return 0;
  uint32_t count; memcpy(&count, prefix + 8, sizeof(count));
  if (!count || count > (header_size - 12) / 8) return 0;
  for (unsigned j = 0; j < image->dlpi_phnum; j++)
    {
      const ElfW(Phdr) *ph = &image->dlpi_phdr[j];
      uintptr_t p = image->dlpi_addr + ph->p_vaddr;
      if (ph->p_type == PT_DYNAMIC && readable(p, ph->p_memsz))
        for (size_t k = 0; k < ph->p_memsz / sizeof(ElfW(Dyn)) && k < 4096; k++)
          {
            ElfW(Dyn) d;
            if (!copy_bytes(&d, p + k * sizeof(d), sizeof(d)) || d.d_tag == DT_NULL) break;
            if (d.d_tag == DT_PLTGOT) { gp = d.d_un.d_ptr; break; }
          }
    }
  for (unsigned j = 0; j < image->dlpi_phnum; j++)
    {
      const ElfW(Phdr) *ph = &image->dlpi_phdr[j];
      if (ph->p_type != PT_LOAD || !(ph->p_flags & PF_X) || !ph->p_memsz) continue;
      if (table_count == TABLES) { overflow = true; return 1; }
      remote_di *di = &tables[table_count++];
      memset(di, 0, sizeof(*di));
      di->start = image->dlpi_addr + ph->p_vaddr;
      di->end = di->start + ph->p_memsz;
      di->gp = gp; di->format = 2; /* UNW_INFO_FORMAT_REMOTE_TABLE */
      di->u.table.base = header;
      di->u.table.length = count; /* 8-byte entries in 8-byte words */
      di->u.table.data = header + 12;
    }
  return 0;
}

typedef struct { uint64_t adds, subs; } loader_epoch;
static int
epoch_cb(struct dl_phdr_info *image, size_t size, void *arg)
{
  (void)size;
  *(loader_epoch *)arg = (loader_epoch){image->dlpi_adds, image->dlpi_subs};
  return 1;
}

static bool
current_images(void)
{
  loader_epoch e = { 0, 0 };
  dl_iterate_phdr(epoch_cb, &e);
  return e.adds == image_adds && e.subs == image_subs;
}

uint64_t
gsp_remote_images(void)
{
  if (!address_space) return 0;
  if (image_epoch && current_images()) return catalog_valid ? image_epoch : 0;
  flush_cache(address_space, 0, 0);
  range_count = table_count = 0; overflow = false;
  dl_iterate_phdr(catalog, NULL);
  image_epoch++;
  catalog_valid = !overflow && current_images();
  if (!catalog_valid) { range_count = table_count = 0; return 0; }
  return image_epoch;
}

#ifdef GSP_REMOTE_TEST
static unsigned test_finds;
unsigned gsp_remote_test_finds(void) { return test_finds; }
#endif

static int
find_info(void *as, uint64_t ip, void *info, int need, void *arg)
{
#ifdef GSP_REMOTE_TEST
  test_finds++;
#endif
  for (unsigned i = 0; i < table_count; i++)
    if (ip >= tables[i].start && ip < tables[i].end)
      {
        int result = search_table(as, ip, &tables[i], info, need, arg);
        if (result < 0) ((walk_context *)arg)->fault = true;
        return result;
      }
  ((walk_context *)arg)->fault = true;
  return NOINFO;
}
static void put_info(void *as, void *info, void *arg)
{ (void)as; (void)info; (void)arg; } /* Remote DWARF put is a no-op. */
static int dynamic_info(void *as, uint64_t *out, void *arg)
{ (void)as; (void)out; (void)arg; return NOINFO; }
#ifdef GSP_REMOTE_TEST
__attribute__((visibility("default"))) _Atomic(void (*)(uintptr_t)) gsp_remote_read_hook;
void gsp_remote_test_flush(void) { flush_cache(address_space, 0, 0); }
#endif

static int
memory(void *as, uint64_t p, uint64_t *out, int write, void *arg)
{
  (void)as;
  walk_context *c = arg;
  if (c->layout_probe)
    {
      c->probe_address = p;
#ifdef GSP_REMOTE_TEST
      if (gsp_remote_test_failure == 3) c->probe_address += 8;
#endif
      return -1; /* ABI probe never dereferences even a valid address. */
    }
#ifdef GSP_REMOTE_TEST
  void (*hook)(uintptr_t) = atomic_load_explicit(&gsp_remote_read_hook, memory_order_acquire);
  if (hook) hook(p);
#endif
  if (++c->reads > 4096 || write || (!inside(p, sizeof(*out), c->lo, c->hi) && !readable(p, sizeof(*out)))
      || !copy_bytes(out, p, sizeof(*out)))
    { c->fault = true; return -1; }
  return 0;
}
static int
reg_value(void *as, int reg, uint64_t *out, int write, void *arg)
{
  (void)as; walk_context *c = arg;
  if (write || reg < 0 || reg >= REMOTE_REGS || reg == 10 || reg == 11) return -3;
  *out = c->regs[reg]; return 0;
}
static int fp_value(void *as, int reg, void *out, int write, void *arg)
{ (void)as; (void)reg; (void)out; (void)write; (void)arg; return -3; }

/* libunwind 1.6 inserted load_offset before the table union without a
   SONAME bump. Probe that binary layout version without reading any target
   memory: the first callback address must be our one-entry table. */
static bool
layout_16_or_newer(void)
{
  _Alignas(8) int32_t entry[2] = { 0, 0 };
  remote_di di = { .start = 0x1000, .end = 0x2000, .format = 2 };
  di.u.table.base = 0x1000;
  di.u.table.length = 1;
  di.u.table.data = (uintptr_t)entry;
  uint64_t info[32] = { 0 };
  walk_context c = { .layout_probe = true };
  int result;
#ifdef GSP_REMOTE_TEST
  if (gsp_remote_test_failure == 2) result = -1;
  else
#endif
    result = search_table(address_space, 0x1100, &di, info, 0, &c);
  if (!c.probe_address) { init_reason = "abi-probe-no-read"; return false; }
  if (result >= 0 || c.probe_address != (uintptr_t)entry)
    { init_reason = "abi-layout"; return false; }
  return true;
}

static __attribute__((noinline)) bool
startup_walk(void)
{
  pthread_attr_t attributes;
  void *stack; size_t size;
  if (pthread_getattr_np(pthread_self(), &attributes)) return false;
  int error = pthread_attr_getstack(&attributes, &stack, &size);
  pthread_attr_destroy(&attributes);
  if (error || size > UINTPTR_MAX - (uintptr_t)stack) return false;
  uint64_t epoch = gsp_remote_images();
  ucontext_t context;
  if (!epoch || gsp_remote_capture(&context)) return false;
  static const int map[17] = { REG_RAX, REG_RDX, REG_RCX, REG_RBX, REG_RSI,
    REG_RDI, REG_RBP, REG_RSP, REG_R8, REG_R9, REG_R10, REG_R11, REG_R12,
    REG_R13, REG_R14, REG_R15, REG_RIP };
  uint64_t regs[17], frames[32];
  for (unsigned i = 0; i < 17; i++)
    regs[i] = i == 10 || i == 11 ? 0 : context.uc_mcontext.gregs[map[i]];
  /* Validate this known frame and its caller, not unrelated loader frames
     above the constructor (which may legitimately have no supported CFI). */
  uint64_t cursor[160];
  walk_context walk = { .regs = regs, .lo = (uintptr_t)stack,
    .hi = (uintptr_t)stack + size, .epoch = epoch };
  if (start_cursor(cursor, address_space, &walk) < 0
      || get_register(cursor, 16, &frames[0]) < 0 || frames[0] != regs[16]
      || step_cursor(cursor) <= 0
      || get_register(cursor, 16, &frames[1]) < 0 || !frames[1]) return false;
  return !walk.fault && current_images();
}

static int
initialize_remote(void)
{
  uint64_t word = 1, copied = 0;
  if (!copy_bytes(&copied, (uintptr_t)&word, sizeof(word)) || copied != word)
    { init_reason = "memory-probe"; return errno ? errno : EIO; }
  void *local = dlopen("libunwind.so.8", RTLD_NOW | RTLD_LOCAL);
  void *remote = dlopen("libunwind-x86_64.so.8", RTLD_NOW | RTLD_LOCAL);
  if (!local || !remote) { init_reason = "library-missing"; return ENOSYS; }
  /* Keep handles for process lifetime. Never copy an uninitialized local AS. */
  gsp_remote_capture = dlsym(local, "_Ux86_64_getcontext");
  void *(*create)(remote_accessors *, int) = dlsym(remote, "_Ux86_64_create_addr_space");
  int (*policy)(void *, int) = dlsym(remote, "_Ux86_64_set_caching_policy");
  flush_cache = dlsym(remote, "_Ux86_64_flush_cache");
  start_cursor = dlsym(remote, "_Ux86_64_init_remote");
  step_cursor = dlsym(remote, "_Ux86_64_step");
  get_register = dlsym(remote, "_Ux86_64_get_reg");
  search_table = dlsym(remote, "_Ux86_64_dwarf_search_unwind_table");
#ifdef GSP_REMOTE_TEST
  if (gsp_remote_test_failure == 1) search_table = NULL;
#endif
  if (!search_table) { init_reason = "search-api-missing"; return ENOSYS; }
  if (!gsp_remote_capture || !create || !policy || !start_cursor || !step_cursor || !get_register || !search_table || !flush_cache)
    { init_reason = "api-missing"; return ENOSYS; }
  remote_accessors a = { .find = find_info, .put = put_info,
    .dynamic = dynamic_info, .memory = memory, .reg = reg_value, .fpreg = fp_value };
  address_space = create(&a, 0);
  /* Retains numeric target addresses for DW_CFA_expression rules; all
     dereferences go through bounded process_vm_readv accessors; flushed on
     loader epoch change. The address space is private to the writer. */
  if (!address_space || policy(address_space, 2) < 0)
    { address_space = NULL; init_reason = "address-space"; return ENOSYS; }
  if (!layout_16_or_newer()) { address_space = NULL; return ENOSYS; }
  init_reason = "startup-walk";
#ifdef GSP_REMOTE_TEST
  if (gsp_remote_test_failure == 4) { address_space = NULL; return ENOSYS; }
#endif
  if (!startup_walk()) { address_space = NULL; return ENOSYS; }
  ready = true; init_reason = "ready";
  return 0;
}


static unsigned
remote_walk(const uint64_t regs[17], uintptr_t lo, uintptr_t hi,
                uint64_t epoch, uint64_t *frames, unsigned capacity, bool validate_epoch, unsigned *truncated)
{
  if (truncated) *truncated = 0;
  if (!epoch || epoch != image_epoch || !lo || hi <= lo || !capacity
      || !inside(regs[7], sizeof(uint64_t), lo, hi)) return 0;
  uint64_t cursor[160];
  walk_context c = { .regs = regs, .lo = lo, .hi = hi, .epoch = epoch };
  if (start_cursor(cursor, address_space, &c) < 0) return 0;
  unsigned n = 0; int step = 0;
  while (n < capacity)
    {
      uint64_t ip = 0;
      if (get_register(cursor, 16, &ip) < 0 || !ip) break;
      frames[n++] = ip;
      /* A bounded valid prefix is useful. Do not read an extra parent merely
         to discover the already-full output buffer. */
      if (n == capacity) break;
      step = step_cursor(cursor);
      if (step <= 0) break;
    }
  /* Any accessor fault/unknown CFI/loader change is partial, never full. */
  bool complete = n == capacity || step == 0;
  if (c.fault || !complete || (validate_epoch && !current_images())) return 0;
  if (truncated) *truncated = n == capacity;
  return n;
}
int
gsp_remote_init(void)
{
  if (!init_done) { init_done = true; init_error = initialize_remote(); }
  return init_error;
}
const char *gsp_remote_init_reason(void) { return init_reason; }
unsigned
gsp_remote_walk(const uint64_t regs[17], uintptr_t lo, uintptr_t hi,
                uint64_t epoch, uint64_t *frames, unsigned capacity)
{
  return ready ? remote_walk(regs, lo, hi, epoch, frames, capacity, true, NULL) : 0;
}

unsigned
gsp_remote_walk_in_pass(const uint64_t regs[17], uintptr_t lo, uintptr_t hi,
                         uint64_t epoch, uint64_t *frames, unsigned capacity, unsigned *truncated)
{
  if (truncated) *truncated = 0;
  return ready ? remote_walk(regs, lo, hi, epoch, frames, capacity, false, truncated) : 0;
}

#else
int gsp_remote_init(void) { return ENOSYS; }
const char *gsp_remote_init_reason(void) { return "architecture"; }
int (*gsp_remote_capture)(ucontext_t *);
uint64_t gsp_remote_images(void) { return 0; }
unsigned gsp_remote_walk(const uint64_t *r, uintptr_t lo, uintptr_t hi,
                         uint64_t e, uint64_t *f, unsigned n)
{ (void)r; (void)lo; (void)hi; (void)e; (void)f; (void)n; return 0; }
unsigned gsp_remote_walk_in_pass(const uint64_t r[17], uintptr_t lo, uintptr_t hi,
                                 uint64_t e, uint64_t *f, unsigned n, unsigned *truncated)
{ (void)r; (void)lo; (void)hi; (void)e; (void)f; (void)n; if (truncated) *truncated = 0; return 0; }

#endif
