/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* gsp_unwind.c - stack walking.

   DWARF unwinding uses libunwind, loaded with dlopen so the agent has no
   build-time dependency on its headers.  Frame-pointer walking is the
   fallback, and is what signal handlers use while the interrupted thread is
   itself inside libunwind (whose caches are not reentrant).  */

#include "gsp_internal.h"

#include <dlfcn.h>
#include <link.h>
#include <string.h>
#include <stdio.h>

/* Local-only libunwind ABI (Linux libunwind 1.6+). The signal ucontext
   prefix is compatible on both architectures. Public cursors need 250
   words on AArch64 and 127 on x86_64; leave room for the current ABI. */
#if defined(__aarch64__)
#define GSP_UNW_CURSOR_WORDS 256
/* UNW_REG_IP is X30 (30), not UNW_AARCH64_PC (32): get_reg special-cases
   it to return the advancing cursor IP rather than a saved register slot. */
#define GSP_UNW_REG_IP 30
#define GSP_UNW_PREFIX "_ULaarch64_"
#elif defined(__x86_64__)
#define GSP_UNW_CURSOR_WORDS 160
#define GSP_UNW_REG_IP 16
#define GSP_UNW_PREFIX "_ULx86_64_"
#else
#error "The Linux recording agent requires x86_64 or aarch64."
#endif
#define GSP_UNW_INIT_SIGNAL_FRAME 1
/* Whether a signal-context sample may call libunwind. Not on AArch64:
   libunwind's local AArch64 unwinder reads stack and CFA memory without
   validation while it steps (1.6 validates only its signal-frame probe),
   and 1.6 rejects pointer-authentication CFI (DW_CFA_AARCH64_negate_ra_state)
   and keeps signed return addresses, so a sample that lands below such a
   frame steps from a guessed frame and can fault the target. That is the
   SIGSEGV seen once in aarch64 CI. The bounded frame-pointer walk below
   cannot fault. GSP_TEST_SIGNAL_FP selects the AArch64 policy elsewhere,
   for tests only. */
#if defined(__aarch64__) || defined(GSP_TEST_SIGNAL_FP)
#define GSP_SIGNAL_LIBUNWIND 0
#else
#define GSP_SIGNAL_LIBUNWIND 1
#endif
/* Unwinds outside signal context (gsp_unwind_here: allocation, I/O and
   refcount hooks) follow the same rule on AArch64: libunwind steps there
   read the same unvalidated memory, and checking its IPs afterwards cannot
   stop a fault inside it.  They walk the agent's own frame records instead
   (the agent is built with frame pointers), within the thread's published
   stack bounds, and keep at most the hook's return address when the bounds
   are not known yet.  A target function built without a frame record
   truncates such a stack; nothing stands in for the missing callers.
   GSP_TEST_HERE_FP selects this policy elsewhere, for tests only. */
#if defined(__aarch64__) || defined(GSP_TEST_HERE_FP)
#define GSP_HERE_LIBUNWIND 0
#else
#define GSP_HERE_LIBUNWIND 1
#endif
#define GSP_UNW_CACHE_PER_THREAD 2

typedef struct { uint64_t opaque[GSP_UNW_CURSOR_WORDS]; } unw_cursor_buf;

static int (*unw_init_local2_fn)(unw_cursor_buf *, ucontext_t *, int);
static int (*unw_step_fn)(unw_cursor_buf *);
static int (*unw_get_reg_fn)(unw_cursor_buf *, int, uint64_t *);
static int (*unw_backtrace_fn)(void **, int);
static bool have_libunwind;
_Static_assert(ATOMIC_LONG_LOCK_FREE == 2,
               "Signal fallback counters require lock-free atomics");
static _Atomic unsigned long allocator_fallbacks;
/* Set by gsp_unwind_signal for the sample it just walked. */
GSP_TLS volatile sig_atomic_t gsp_unwind_alloc_fallback;
GSP_TLS volatile sig_atomic_t gsp_unwind_in_agent;
GSP_TLS volatile sig_atomic_t gsp_unwind_cpu;
/* Set by gsp_unwind_signal when frame 1 of that sample came from LR. */
GSP_TLS volatile sig_atomic_t gsp_unwind_lr_frame;
GSP_TLS volatile sig_atomic_t gsp_unwind_sample_attribution;
GSP_TLS volatile uintptr_t gsp_real_frame;
GSP_TLS volatile uintptr_t gsp_real_caller_fp;
GSP_TLS volatile uintptr_t gsp_real_ra;
GSP_TLS volatile sig_atomic_t gsp_hook_work_depth;

/* Its address marks samples taken inside an interposer's real call; see
   gsp_internal.h.  The body exists only so the function has a symbol and
   a distinct address.  */
__attribute__((noinline, used)) void
gsp_real_call(void)
{
  __asm__ volatile("" ::: "memory");
}

__attribute__((noinline, used)) void
gsp_agent_work(void)
{
  __asm__ volatile("" ::: "memory");
}

#if defined(__aarch64__) || defined(GSP_TEST_VALIDATE_IP)
#define GSP_VALIDATE_IP 1
#define GSP_EXEC_RANGES 4096
/* Fixed atomic slots avoid allocation, reader locks and reclamation hazards.
   A signal interrupting publication fails closed immediately; it never spins.
   All slots and generation use seq_cst to keep snapshot validation ordered. */
_Static_assert(ATOMIC_LONG_LOCK_FREE == 2 && ATOMIC_INT_LOCK_FREE == 2,
               "Signal-context executable range checks require lock-free atomics");
static _Atomic uintptr_t exec_ranges[GSP_EXEC_RANGES][2];
static atomic_uint exec_generation, exec_count;
static _Atomic uint64_t invalid_ip_fallbacks;

typedef struct exec_scan
{
  unsigned count;
  bool overflow;
} exec_scan;

static int
exec_image_cb(struct dl_phdr_info *pi, size_t size, void *data)
{
  exec_scan *scan = data;
  (void)size;
  for (unsigned i = 0; i < pi->dlpi_phnum; i++)
    {
      const ElfW(Phdr) *ph = &pi->dlpi_phdr[i];
      if (ph->p_type != PT_LOAD || !(ph->p_flags & PF_X) || !ph->p_memsz)
        continue;
      uintptr_t lo = (uintptr_t)pi->dlpi_addr + ph->p_vaddr;
      if (scan->count == GSP_EXEC_RANGES || lo < (uintptr_t)pi->dlpi_addr
          || ph->p_memsz > UINTPTR_MAX - lo)
        {
          scan->overflow = true;
          return 1;
        }
      atomic_store(&exec_ranges[scan->count][0], lo);
      atomic_store(&exec_ranges[scan->count][1], lo + ph->p_memsz);
      scan->count++;
    }
  return 0;
}

void
gsp_unwind_refresh_images(void)
{
  exec_scan scan = { 0, false };
  /* Serialized by images_lock, or startup before the writer/timers exist. */
  atomic_fetch_add(&exec_generation, 1);
  dl_iterate_phdr(exec_image_cb, &scan);
  atomic_store(&exec_count, scan.overflow ? 0 : scan.count);
  atomic_fetch_add(&exec_generation, 1);
}

static bool
executable_ip(uintptr_t ip)
{
  unsigned generation = atomic_load(&exec_generation);
  if (generation & 1)
    return false;
  unsigned count = atomic_load(&exec_count);
  bool found = false;
  for (unsigned i = 0; i < count; i++)
    if (ip >= atomic_load(&exec_ranges[i][0])
        && ip < atomic_load(&exec_ranges[i][1]))
      {
        found = true;
        break;
      }
  return found && generation == atomic_load(&exec_generation);
}

static void
emit_ip_stats(void)
{
  uint64_t count = atomic_load(&invalid_ip_fallbacks);
  if (count)
    {
      char message[160];
      snprintf(message, sizeof(message),
               "Unwind executable-IP validation fallbacks: %llu (invalid IP or image snapshot unavailable).",
               (unsigned long long)count);
      gsp_writer_emit(GSP_REC_DIAGNOSTIC, GSP_DIAGNOSTIC_UNWIND_LIMITED,
                      gsp_now(), 0, message, strlen(message) + 1, NULL, 0);
    }
}
#else
void gsp_unwind_refresh_images(void) { }
static void emit_ip_stats(void) { }
#endif

void
gsp_unwind_emit_stats(void)
{
  emit_ip_stats();
  unsigned long count = atomic_load_explicit(&allocator_fallbacks,
                                             memory_order_relaxed);
  if (count)
    {
      char message[160];
      snprintf(message, sizeof(message),
               "Allocator-interrupted signal frame-pointer fallbacks: %lu; caller stacks may be shallow.",
               count);
      gsp_writer_emit(GSP_REC_DIAGNOSTIC, GSP_DIAGNOSTIC_UNWIND_LIMITED,
                      gsp_now(), 0, message, strlen(message) + 1, NULL, 0);
    }
}

/* Resolve in normal startup context, before sampling timers exist. A target
   executable can COPY-relocate _r_debug; that interposed copy is stale on
   older glibc. DT_DEBUG is filled by the loader with its authoritative object.
   The main executable is the first dl_iterate_phdr object, PIE or not. */
static struct r_debug *loader_debug = &_r_debug;

static int
find_loader_debug(struct dl_phdr_info *info, size_t size, void *opaque)
{
  (void)size;
  struct r_debug **result = opaque;
  for (ElfW(Half) i = 0; i < info->dlpi_phnum; i++)
    if (info->dlpi_phdr[i].p_type == PT_DYNAMIC)
      {
        const ElfW(Phdr) *ph = &info->dlpi_phdr[i];
        const ElfW(Dyn) *dyn = (const void *)(info->dlpi_addr + ph->p_vaddr);
        size_t count = ph->p_memsz / sizeof(*dyn);
        for (size_t j = 0; j < count && dyn[j].d_tag != DT_NULL; j++)
          if (dyn[j].d_tag == DT_DEBUG && dyn[j].d_un.d_ptr)
            {
              *result = (struct r_debug *)(uintptr_t)dyn[j].d_un.d_ptr;
              return 1;
            }
      }
  return 1; /* Never inspect a DSO's dynamic table instead of the main one. */
}

static void
init_loader_debug(void)
{
  struct r_debug *debug = &_r_debug;
  dl_iterate_phdr(find_loader_debug, &debug);
  loader_debug = debug;
}

void
gsp_unwind_init(void)
{
  void *h;

  init_loader_debug();
  gsp_unwind_refresh_images();
  if (gsp_cfg.unwind_fp)
    goto limited;
  h = dlopen("libunwind.so.8", RTLD_NOW | RTLD_LOCAL);
  if (h == NULL)
    h = dlopen("libunwind.so", RTLD_NOW | RTLD_LOCAL);
  if (h == NULL)
    goto limited;
  unw_init_local2_fn = dlsym(h, GSP_UNW_PREFIX "init_local2");
  unw_step_fn = dlsym(h, GSP_UNW_PREFIX "step");
  unw_get_reg_fn = dlsym(h, GSP_UNW_PREFIX "get_reg");
  unw_backtrace_fn = dlsym(h, "unw_backtrace");
  int (*set_policy)(void *, int) = dlsym(h, GSP_UNW_PREFIX "set_caching_policy");
  void **space = dlsym(h, GSP_UNW_PREFIX "local_addr_space");
  if (set_policy && space)
    set_policy(*space, GSP_UNW_CACHE_PER_THREAD);
  have_libunwind = unw_init_local2_fn && unw_step_fn && unw_get_reg_fn;
  if (have_libunwind)
    return;
limited:
  {
    /* Called before the writer thread starts, after the stream header. */
    const char *message = gsp_cfg.unwind_fp
      ? "Frame-pointer unwinding selected; stacks require frame pointers."
      : "Full stack unwinding unavailable: install libunwind; using frame pointers.";
    gsp_writer_emit(GSP_REC_DIAGNOSTIC, GSP_DIAGNOSTIC_UNWIND_LIMITED,
                    gsp_now(), 0, message, strlen(message) + 1, NULL, 0);
  }
}

/* libunwind calls dl_iterate_phdr, which takes the loader lock; while the
   loader is changing the link map a signal-context DWARF unwind could
   deadlock, so fall back to frame pointers then.  */
bool
gsp_loader_busy(void)
{
  return ((volatile struct r_debug *)loader_debug)->r_state != RT_CONSISTENT;
}

static inline bool
in_stack(gsp_thread *t, uintptr_t p, uintptr_t sp)
{
  /* Functions built without frame pointers can leave arbitrary chain values.
     Check the upper bound before subtracting: p + frame_size can wrap.  */
  if (t->stack_hi)
    return p >= sp && p >= t->stack_lo && p <= t->stack_hi
      && t->stack_hi - p >= 2 * sizeof(uintptr_t);
  return p >= sp && p - sp < (64u << 20);
}

/* Follow the frame-record chain from fp, appending return addresses after
   the n frames already in frames.  */
static unsigned
walk_chain(gsp_thread *t, uintptr_t fp, uintptr_t sp, uint64_t *frames,
           unsigned n, unsigned max)
{
  while (n < max && (fp & 7) == 0 && in_stack(t, fp, sp))
    {
      /* AAPCS64 and x86_64 both store [previous FP, return address]. */
      uintptr_t next = ((uintptr_t *)fp)[0];
      uintptr_t ret = gsp_strip_return_address(((uintptr_t *)fp)[1]);
      if (ret < 4096)
        break;
      frames[n++] = ret;
      if (next <= fp)
        break;
      sp = fp;
      fp = next;
    }
  return n;
}

static unsigned
walk_frame_pointers(gsp_thread *t, uintptr_t pc, uintptr_t fp, uintptr_t sp,
                    uint64_t *frames, unsigned max)
{
  if (max == 0)
    return 0;
  frames[0] = gsp_strip_return_address(pc);
  return walk_chain(t, fp, sp, frames, 1, max);
}

#if defined(__aarch64__)
/* A sample in a leaf built without a frame record (the AArch64 default)
   finds x29 still pointing at the caller's record, so the walk would go
   straight from the leaf to the caller's caller: the leaf's own return
   address is only in LR.  Emit LR as frame 1 when it is a plausible return
   address that the x29 record does not already hold.  LR is a register: no
   memory read beyond the record the walk checks anyway.  In a function that
   has made a call since its prologue, LR is stale and points into that same
   function; GSP_FRAMES_LR_CALLER lets readers drop such a frame.  */
static unsigned
walk_frame_pointers_lr(gsp_thread *t, uintptr_t pc, uintptr_t lr,
                       uintptr_t fp, uintptr_t sp, uint64_t *frames,
                       unsigned max)
{
  if (max == 0)
    return 0;
  frames[0] = gsp_strip_return_address(pc);
  lr = gsp_strip_return_address(lr);
  if (max > 1 && lr >= 4096 && (fp & 7) == 0 && in_stack(t, fp, sp)
      && lr != gsp_strip_return_address(((uintptr_t *)fp)[1]))
    {
      frames[1] = lr;
      gsp_unwind_lr_frame = 1;
      return walk_chain(t, fp, sp, frames, 2, max);
    }
  return walk_chain(t, fp, sp, frames, 1, max);
}
#endif

/* Interrupted inside an interposer's real call: frames 0-2 are the PC, the
   gsp_real_call marker and the interposer's caller, then the caller's
   frame chain from the frame pointer saved when the real call began.  The
   walk never goes through libc's own frames, which may have no frame
   records.  The saved frame is used only while it is still on this stack
   and still holds the words copied from it.  Returns 0 when not in a real
   call.  Loads, compares and stores only.  */
static unsigned
real_call_frames(gsp_thread *t, uintptr_t pc, uintptr_t sp, uint64_t *frames,
                 unsigned max, bool chain)
{
#ifdef GSP_TEST_NO_REAL_CALL_FRAME
  /* Test builds only (Tests/real-call-checks.py): the control agent that
     proves the fixtures still reach the real-call case.  */
  (void)t; (void)pc; (void)sp; (void)frames; (void)max; (void)chain;
  return 0;
#else
  uintptr_t rec = gsp_real_frame;
  if (rec == 0 || max < 3 || !gsp_unwind_cpu)
    return 0;
  /* An interposer reached from inside the agent: the agent's own work, not
     a real call of the target's.  */
  if (gsp_unwind_in_agent)
    return 0;
  /* The interposer's own frame record, live on this thread's stack while
     the scope lasts.  A checked scope (bit 0) also left copies of its two
     words: a frame an exception unwound past no longer matches them once
     its stack is reused, and is below sp until then.  */
  bool checked = rec & 1;
  rec &= ~(uintptr_t)1;
  if ((rec & 7) != 0 || !in_stack(t, rec, sp))
    return 0;
  uintptr_t caller_fp = ((uintptr_t *)rec)[0], ra = ((uintptr_t *)rec)[1];
  if (checked)
    {
      atomic_signal_fence(memory_order_seq_cst);
      if (caller_fp != gsp_real_caller_fp || ra != gsp_real_ra)
        return 0;
    }
  if (gsp_strip_return_address(ra) < 4096)
    return 0;
  frames[0] = gsp_strip_return_address(pc);
  frames[1] = (uint64_t)(uintptr_t)gsp_real_call + 1;
  gsp_unwind_sample_attribution = GSP_FRAMES_REAL_CALL;
  frames[2] = gsp_strip_return_address(ra);
  if (!chain)
    return 3;
  return walk_chain(t, caller_fp, rec, frames, 3, max);
#endif
}

/* Interrupted in an allocator interposer outside its real call (its
   bookkeeping, or the leak scan's locked section), or in a timed I/O
   interposer's bookkeeping (GSP_AGENT_WORK_SCOPE): the agent's own work.
   Such samples are walked with frame pointers (the allocator fallback), and
   from a leaf without a frame record (vdso clock_gettime, libc) that walk
   skips the interposer's frame and lands in its caller, so the agent would
   not appear.  Frame 1 is the gsp_agent_work marker; readers show the
   sample as recording overhead.  Returns 0 otherwise.  */
static unsigned
agent_work_frames(gsp_thread *t, uintptr_t pc, uintptr_t fp, uintptr_t sp,
                  uint64_t *frames, unsigned max)
{
#ifdef GSP_TEST_NO_REAL_CALL_FRAME
  (void)t; (void)pc; (void)fp; (void)sp; (void)frames; (void)max;
  return 0;
#else
  if ((!gsp_allocator_depth && !gsp_hook_work_depth) || gsp_real_frame != 0 || max < 2
      || !gsp_unwind_cpu)
    return 0;
  frames[0] = gsp_strip_return_address(pc);
  frames[1] = (uint64_t)(uintptr_t)gsp_agent_work + 1;
  gsp_unwind_sample_attribution = GSP_FRAMES_RECORDING_OVERHEAD;
  return walk_chain(t, fp, sp, frames, 2, max);
#endif
}

unsigned
gsp_unwind_signal(gsp_thread *t, void *ucontext, uint64_t *frames,
                  unsigned max)
{
  ucontext_t *uc = ucontext;
  uintptr_t pc = (uintptr_t)GSP_CONTEXT_PC(uc);
  uintptr_t fp = (uintptr_t)GSP_CONTEXT_FP(uc);
  uintptr_t sp = (uintptr_t)GSP_CONTEXT_SP(uc);

  gsp_unwind_alloc_fallback = 0;
  gsp_unwind_lr_frame = 0;
  gsp_unwind_sample_attribution = 0;
#if !defined(GSP_TEST_NO_AGENT_WORK_FRAME) && !defined(GSP_TEST_NO_REAL_CALL_FRAME)
  /* Snapshot the interrupted context, not the sampler's own gsp_in_agent
     increment. A live real-call boundary takes precedence over bookkeeping. */
  if (gsp_unwind_cpu && !gsp_real_frame
      && (gsp_unwind_in_agent || gsp_allocator_depth || gsp_hook_work_depth))
    gsp_unwind_sample_attribution = GSP_FRAMES_RECORDING_OVERHEAD;
#endif
  if (max == 0)
    return 0;
#if !GSP_SIGNAL_LIBUNWIND
  /* Without known stack bounds, in_stack would accept a frame pointer up to
     64 MiB above sp, which can be past the stack's top: keep only the PC. */
  if (!__atomic_load_n(&t->stack_hi, __ATOMIC_ACQUIRE))
    {
      frames[0] = gsp_strip_return_address(pc);
      return 1;
    }
  {
    unsigned n = real_call_frames(t, pc, sp, frames, max, true);
    if (!n)
      n = agent_work_frames(t, pc, fp, sp, frames, max);
    if (n)
      return n;
  }
#else
#ifndef GSP_TEST_NO_AGENT_WORK_FRAME
  /* Interrupted inside the agent's own libunwind call (gsp_unwind_here for
     an allocation, I/O or refcount stack, or a signal unwind).  libunwind
     has no frame records, so the walk below goes from its PC straight to
     the target's frames and the agent never appears: readers would charge
     the unwinding to the target as libunwind time.  Put an address inside
     gsp_unwind_here at index 1 so readers' leading-agent-run rule drops
     these frames, as it does when the agent's own frames are visible.
     Readers look a caller frame up at address - 1, so use the function's
     address + 1: that lookup lands on its first byte.  Address arithmetic
     and one store; nothing here locks or allocates.  */
  if (t->in_unwind && max > 1)
    {
      if (gsp_unwind_cpu)
        gsp_unwind_sample_attribution = GSP_FRAMES_RECORDING_OVERHEAD;
      frames[0] = gsp_strip_return_address(pc);
      frames[1] = (uint64_t)(uintptr_t)gsp_unwind_here + 1;
      return walk_chain(t, fp, sp, frames, 2, max);
    }
#endif
  {
    unsigned n = real_call_frames(t, pc, sp, frames, max, true);
    if (!n)
      n = agent_work_frames(t, pc, fp, sp, frames, max);
    if (n)
      {
        /* Still a frame-pointer walk inside the allocator: count it as the
           allocator fallback, as before these markers.  */
        if (have_libunwind && gsp_allocator_depth && !t->in_unwind
            && !gsp_loader_busy())
          {
            atomic_fetch_add_explicit(&allocator_fallbacks, 1,
                                      memory_order_relaxed);
            gsp_unwind_alloc_fallback = 1;
          }
        return n;
      }
  }
  if (have_libunwind && !t->in_unwind && !gsp_loader_busy())
    {
      /* A signal may interrupt malloc while its arena lock is held. Libunwind
         can allocate even after cache warmup, so it must not run in that
         case. Do not use gsp_in_agent: the sampler itself has already raised
         it. Count only samples that would otherwise have used libunwind, so
         frame-pointer-only recordings do not report spurious fallbacks. */
#ifdef GSP_TEST_IGNORE_ALLOCATOR_DEPTH
      /* Test harnesses build this variant as the expected-failure control
         that proves their fixtures still reach the deadlock. Never release. */
      if (0)
#else
      if (gsp_allocator_depth)
#endif
        {
          atomic_fetch_add_explicit(&allocator_fallbacks, 1,
                                    memory_order_relaxed);
          gsp_unwind_alloc_fallback = 1;
          return walk_frame_pointers(t, pc, fp, sp, frames, max);
        }
      unw_cursor_buf cursor;
      unsigned n = 0;
      bool invalid_ip = false;

      t->in_unwind = 1;
      if (unw_init_local2_fn(&cursor, uc, GSP_UNW_INIT_SIGNAL_FRAME) == 0)
        {
          do
            {
              uint64_t ip;
              if (unw_get_reg_fn(&cursor, GSP_UNW_REG_IP, &ip) != 0 || ip == 0)
                break;
              ip = gsp_strip_return_address(ip);
#ifdef GSP_VALIDATE_IP
              if (!executable_ip(ip))
                {
                  invalid_ip = true;
                  atomic_fetch_add_explicit(&invalid_ip_fallbacks, 1, memory_order_relaxed);
                  break;
                }
#endif
              frames[n++] = ip;
            }
          while (n < max && unw_step_fn(&cursor) > 0);
        }
      t->in_unwind = 0;
      if (!invalid_ip && n > 1)
        return n;
    }
#endif
#if defined(__aarch64__)
  return walk_frame_pointers_lr(t, pc, (uintptr_t)GSP_CONTEXT_REGS(uc)[30],
                                fp, sp, frames, max);
#else
  return walk_frame_pointers(t, pc, fp, sp, frames, max);
#endif
}

/* Unwind the calling thread, dropping the agent's own frames.  */
unsigned
gsp_unwind_here(gsp_thread *t, uint64_t *frames, unsigned max)
{
  void *raw[GSP_MAX_FRAMES + 8];
  int n = 0;
  unsigned out = 0;
  int i;

  if (max > GSP_MAX_FRAMES)
    max = GSP_MAX_FRAMES;
#if GSP_HERE_LIBUNWIND
  if (have_libunwind && unw_backtrace_fn && t != NULL)
    {
      t->in_unwind = 1;
      n = unw_backtrace_fn(raw, (int)max + 8);
      t->in_unwind = 0;
#ifdef GSP_VALIDATE_IP
      for (i = 0; i < n; i++)
        if (!executable_ip(gsp_strip_return_address((uintptr_t)raw[i])))
          {
            atomic_fetch_add_explicit(&invalid_ip_fallbacks, 1, memory_order_relaxed);
            n = 0;
            break;
          }
#endif
    }
#endif
#if !GSP_HERE_LIBUNWIND
  {
    uintptr_t fp = (uintptr_t)__builtin_frame_address(0);
    uint64_t tmp[GSP_MAX_FRAMES + 8];

    /* Without published bounds in_stack would accept a record up to 64 MiB
       above sp: keep only this function's return address (into the hook),
       which the agent-frame trim below then drops.  Bounds are never looked
       up here: that would call into libc from an allocation hook.  */
    if (t == NULL || !__atomic_load_n(&t->stack_hi, __ATOMIC_ACQUIRE))
      {
        tmp[0] = gsp_strip_return_address((uintptr_t)__builtin_return_address(0));
        n = 1;
      }
    else
      /* This function's own record holds its return address, so the walk
         starts there: one frame per caller, none repeated.  */
      n = (int)walk_chain(t, fp, fp, tmp, 0, max + 8);
    for (i = 0; i < n; i++)
      raw[i] = (void *)(uintptr_t)tmp[i];
  }
#else
  if (n <= 0)
    {
      uintptr_t fp = (uintptr_t)__builtin_frame_address(0);
      uintptr_t sp = fp;
      uint64_t tmp[GSP_MAX_FRAMES + 8];
      gsp_thread dummy;

      if (t == NULL)
        {
          memset(&dummy, 0, sizeof(dummy));
          t = &dummy;
        }
      n = (int)walk_frame_pointers(t, (uintptr_t)__builtin_return_address(0),
                                   fp, sp, tmp, max + 8);
      for (i = 0; i < n; i++)
        raw[i] = (void *)(uintptr_t)tmp[i];
    }
#endif
  /* The walk starts inside libunwind, then the agent (unwinder, hook,
     interposed malloc).  Skip exactly that leading run: agent frames
     further down (e.g. the objc_alloc_init interposer) are real callers.  */
  for (i = 0; i < n; i++)
    raw[i] = (void *)gsp_strip_return_address((uintptr_t)raw[i]);
  int first = 0;
#define IN_AGENT(pc) ((uintptr_t)(pc) >= gsp_agent_text_lo && (uintptr_t)(pc) < gsp_agent_text_hi)
  while (first < n && first < 8 && !IN_AGENT(raw[first]))
    first++;
  if (first < n && IN_AGENT(raw[first]))
    {
      while (first < n && IN_AGENT(raw[first]))
        first++;
    }
  else
    first = 0;
#undef IN_AGENT
  for (i = first; i < n && out < max; i++)
    frames[out++] = (uintptr_t)raw[i];
  /* Every frame of a here-unwind is a return address, the first one too:
     it points after the call into the agent (the allocation, I/O or
     refcount hook), at the next statement or, after a call the compiler
     knows does not return, at the next function.  Readers take frame 0 as
     an exact PC (right for signal samples), so store the call itself.
     Deeper frames are left alone: readers already step back from those. */
  if (out > 0 && frames[0] > 0)
    frames[0]--;
  return out;
}

uint32_t
gsp_current_stack_id(gsp_thread *t)
{
  uint64_t frames[GSP_MAX_FRAMES];
  unsigned n = gsp_unwind_here(t, frames, gsp_cfg.alloc_frames);
  return gsp_intern_stack(frames, n);
}
