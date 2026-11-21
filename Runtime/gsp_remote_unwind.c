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
#include <stdbool.h>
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
} remote_accessors;
typedef struct { uintptr_t lo, hi; } remote_range;
typedef struct
{
  const uint64_t *regs;
  uintptr_t lo, hi;
  uint64_t epoch;
  bool fault;
  unsigned reads;
} walk_context;
static remote_range ranges[RANGES];
static remote_di tables[TABLES];
static unsigned range_count, table_count;
static bool overflow, catalog_valid;
static uint64_t image_epoch, image_adds, image_subs;
static void *address_space;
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
          ranges[range_count++] = (remote_range){ p, p + ph->p_memsz };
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
void (*gsp_remote_read_hook)(uintptr_t);
void gsp_remote_test_flush(void) { flush_cache(address_space, 0, 0); }
#endif

static int
memory(void *as, uint64_t p, uint64_t *out, int write, void *arg)
{
  (void)as;
  walk_context *c = arg;
#ifdef GSP_REMOTE_TEST
  if (gsp_remote_read_hook) gsp_remote_read_hook(p);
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

int
gsp_remote_init(void)
{
  uint64_t word = 1, copied = 0;
  if (!copy_bytes(&copied, (uintptr_t)&word, sizeof(word)) || copied != word)
    return errno ? errno : EIO;
  void *local = dlopen("libunwind.so.8", RTLD_NOW | RTLD_LOCAL);
  void *remote = dlopen("libunwind-x86_64.so.8", RTLD_NOW | RTLD_LOCAL);
  if (!local || !remote) return ENOSYS;
  /* Keep handles for process lifetime. Never copy an uninitialized local AS. */
  gsp_remote_capture = dlsym(local, "_Ux86_64_getcontext");
  void *(*create)(remote_accessors *, int) = dlsym(remote, "_Ux86_64_create_addr_space");
  int (*policy)(void *, int) = dlsym(remote, "_Ux86_64_set_caching_policy");
  flush_cache = dlsym(remote, "_Ux86_64_flush_cache");
  start_cursor = dlsym(remote, "_Ux86_64_init_remote");
  step_cursor = dlsym(remote, "_Ux86_64_step");
  get_register = dlsym(remote, "_Ux86_64_get_reg");
  search_table = dlsym(remote, "_Ux86_64_dwarf_search_unwind_table");
  if (!gsp_remote_capture || !create || !policy || !start_cursor || !step_cursor || !get_register || !search_table || !flush_cache)
    return ENOSYS;
  remote_accessors a = { .find = find_info, .put = put_info,
    .dynamic = dynamic_info, .memory = memory, .reg = reg_value, .fpreg = fp_value };
  address_space = create(&a, 0);
  /* Retains numeric target addresses for DW_CFA_expression rules; all
     dereferences go through bounded process_vm_readv accessors; flushed on
     loader epoch change. The address space is private to the writer. */
  if (!address_space || policy(address_space, 2) < 0)
    { address_space = NULL; return ENOSYS; }
  return 0;
}


unsigned
gsp_remote_walk(const uint64_t regs[17], uintptr_t lo, uintptr_t hi,
                uint64_t epoch, uint64_t *frames, unsigned capacity)
{
  if (!epoch || epoch != image_epoch || !lo || hi <= lo || !capacity
      || !inside(regs[7], sizeof(uint64_t), lo, hi)) return 0;
  uint64_t cursor[160];
  walk_context c = { regs, lo, hi, epoch, false, 0 };
  if (start_cursor(cursor, address_space, &c) < 0) return 0;
  unsigned n = 0; int step = 0;
  while (n < capacity)
    {
      uint64_t ip = 0;
      if (get_register(cursor, 16, &ip) < 0 || !ip) break;
      frames[n++] = ip;
      step = step_cursor(cursor);
      if (step <= 0) break;
    }
  /* Any accessor fault/unknown CFI/loader change is partial, never full. */
  return !c.fault && step == 0 && current_images() ? n : 0;
}
#else
int gsp_remote_init(void) { return ENOSYS; }
int (*gsp_remote_capture)(ucontext_t *);
uint64_t gsp_remote_images(void) { return 0; }
unsigned gsp_remote_walk(const uint64_t *r, uintptr_t lo, uintptr_t hi,
                         uint64_t e, uint64_t *f, unsigned n)
{ (void)r; (void)lo; (void)hi; (void)e; (void)f; (void)n; return 0; }
#endif
