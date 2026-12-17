/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Native ABI smoke: compiled and executed by each Linux architecture job. */
#define GSP_TEST_VALIDATE_IP 1
#include "../../Runtime/gsp_unwind.c"
#if defined(__aarch64__)
#include <asm/hwcap.h>
#include <sys/auxv.h>
#endif
#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>

/* Which normal-context (hook) unwinder this build should use.  AArch64, and
   x86_64 built with GSP_TEST_HERE_FP, must walk frame pointers only; plain
   x86_64 must still pick libunwind when it is loaded.  This is the test's
   expectation, independent of how gsp_unwind.c spells its own policy.  */
#if defined(__aarch64__) || defined(GSP_TEST_HERE_FP)
#define EXPECT_HERE_FP 1
#else
#define EXPECT_HERE_FP 0
#endif

/* Link the actual walker in this fixture, without the preload constructor. */
static char last_diagnostic[160];
static unsigned fake_init_calls;
gsp_config gsp_cfg;
/* The signal unwinder reads the allocator guard; gsp_alloc.c defines it. */
GSP_TLS volatile sig_atomic_t gsp_allocator_depth;
uintptr_t gsp_agent_text_lo, gsp_agent_text_hi;
void
gsp_writer_emit(uint16_t type, uint32_t aux, uint64_t time, uint32_t tid,
                const void *a, size_t alen, const void *b, size_t blen)
{
  (void)type; (void)aux; (void)time; (void)tid;
  (void)alen; (void)b; (void)blen;
  if (type == GSP_REC_DIAGNOSTIC)
    snprintf(last_diagnostic, sizeof(last_diagnostic), "%s", (const char *)a);
}
uint32_t
gsp_intern_stack(const uint64_t *frames, unsigned n)
{
  (void)frames; (void)n;
  return 0;
}

static void
check_frame_record(uintptr_t return_address)
{
  uintptr_t record[2] = { 0, return_address };
  uint64_t frames[3] = { 0 };
  gsp_thread thread = { 0 };
  thread.stack_lo = (uintptr_t)record;
  thread.stack_hi = (uintptr_t)(record + 2);
  assert(walk_frame_pointers(&thread, return_address, (uintptr_t)record,
                            (uintptr_t)record, frames, 3) == 2);
  assert(frames[0] == 0x12345000 && frames[1] == 0x12345000);
}

static int
fake_init(unw_cursor_buf *cursor, ucontext_t *uc, int flags)
{
  (void)cursor; (void)uc; (void)flags;
  fake_init_calls++;
  return 0;
}
static int
fake_ip(unw_cursor_buf *cursor, int reg, uint64_t *ip)
{
  (void)cursor; (void)reg;
  *ip = UINT64_C(0x12345000); /* Not a mapped executable image. */
  return 0;
}
static int
unexpected_step(unw_cursor_buf *cursor)
{
  (void)cursor;
  assert(!"invalid IP must stop before another libunwind step");
  return 0;
}
static void
check_invalid_ip_fallback(void)
{
  gsp_unwind_refresh_images();
  assert(executable_ip((uintptr_t)&check_frame_record));
  uintptr_t record[2] = { 0, 0x12345000 };
  assert(!executable_ip((uintptr_t)record));
  assert(!executable_ip(0x12345000));
  /* An interrupted publisher must fail closed, without waiting for itself. */
  atomic_fetch_add(&exec_generation, 1);
  assert(!executable_ip((uintptr_t)&check_frame_record));
  atomic_fetch_add(&exec_generation, 1);
  ucontext_t uc = { 0 };
  GSP_CONTEXT_PC(&uc) = 0x12345000;
  GSP_CONTEXT_FP(&uc) = (uintptr_t)record;
  GSP_CONTEXT_SP(&uc) = (uintptr_t)record;
  gsp_thread thread = { 0 };
  thread.stack_lo = (uintptr_t)record;
  thread.stack_hi = (uintptr_t)(record + 2);
  uint64_t frames[3] = { 0 };
  have_libunwind = true;
  unw_init_local2_fn = fake_init;
  unw_get_reg_fn = fake_ip;
  unw_step_fn = unexpected_step;
  unsigned count = gsp_unwind_signal(&thread, &uc, frames, 3);
  uint64_t fallbacks = atomic_load(&invalid_ip_fallbacks);
#if GSP_SIGNAL_LIBUNWIND
  /* libunwind reports an IP outside every image: the sample falls back to
     frame pointers and the fallback is counted. */
  if (count != 2 || fake_init_calls != 1 || fallbacks != 1 || thread.in_unwind)
    fprintf(stderr, "invalid-IP fixture: frames=%u init_calls=%u counter=%llu "
            "in_unwind=%d loader_busy=%d r_state=%d\n", count, fake_init_calls,
            (unsigned long long)fallbacks, thread.in_unwind, gsp_loader_busy(),
            (int)_r_debug.r_state);
  assert(count == 2);
  assert(frames[0] == 0x12345000 && frames[1] == 0x12345000);
  assert(fake_init_calls == 1);
  assert(fallbacks == 1);
  assert(!thread.in_unwind);
  gsp_unwind_emit_stats();
  assert(strstr(last_diagnostic, "fallbacks: 1 "));
  have_libunwind = false;
  puts("PASS executable image ranges, interrupted publication, invalid-IP fallback and trace counter");
#else
  /* The AArch64 policy: even with libunwind loaded, a signal-context sample
     never calls it. The bounded frame-pointer walk gives the PC and the
     record's return address, and nothing is counted as a fallback. */
  if (count < 2 || fake_init_calls != 0 || fallbacks != 0 || thread.in_unwind)
    fprintf(stderr, "frame-pointer policy fixture: frames=%u init_calls=%u counter=%llu "
            "in_unwind=%d\n", count, fake_init_calls, (unsigned long long)fallbacks,
            thread.in_unwind);
  assert(count >= 2);
  assert(frames[0] == 0x12345000 && frames[1] == 0x12345000);
  assert(fake_init_calls == 0);
  assert(fallbacks == 0);
  assert(!thread.in_unwind);
  have_libunwind = false;
  puts("PASS executable image ranges, interrupted publication, and signal samples that never call libunwind");
#endif
}

/* Allocation, I/O and refcount hooks unwind with gsp_unwind_here.  A trap
   stands in for libunwind's unw_backtrace: on the frame-pointer policy it
   must never be called, with or without known stack bounds.  */
static unsigned trap_backtrace_calls;
static int
trap_backtrace(void **buffer, int size)
{
  (void)buffer; (void)size;
  trap_backtrace_calls++;
  return 0;
}

static uint64_t here_frames[GSP_MAX_FRAMES];

__attribute__((noinline)) static unsigned
here_leaf(gsp_thread *t, unsigned max)
{
  unsigned n = gsp_unwind_here(t, here_frames, max);
  __asm__ volatile ("" ::: "memory");   /* keep the call out of tail position */
  return n;
}

__attribute__((noinline)) static unsigned
here_caller(gsp_thread *t, unsigned max)
{
  unsigned n = here_leaf(t, max);
  __asm__ volatile ("" ::: "memory");
  return n;
}

static bool
frames_reach(unsigned n, uintptr_t function)
{
  /* A return address into the function: after its entry, within 512 bytes
     (here_caller is a few instructions at -O0 and -O2).  */
  for (unsigned i = 0; i < n; i++)
    if (here_frames[i] > function && here_frames[i] - function < 512)
      return true;
  return false;
}

static void
check_here_policy(void)
{
  pthread_attr_t attr;
  void *base;
  size_t size;
  gsp_thread thread = { 0 };
#if EXPECT_HERE_FP
  gsp_thread unbounded = { 0 };
#endif
  unsigned n;
  uint64_t invalid_before = atomic_load(&invalid_ip_fallbacks);
  uint64_t allocator_before = atomic_load(&allocator_fallbacks);

  assert(pthread_getattr_np(pthread_self(), &attr) == 0);
  assert(pthread_attr_getstack(&attr, &base, &size) == 0);
  pthread_attr_destroy(&attr);
  thread.stack_lo = (uintptr_t)base;
  __atomic_store_n(&thread.stack_hi, (uintptr_t)base + size, __ATOMIC_RELEASE);
  /* No agent range: nothing is trimmed as the agent's own frames.  */
  gsp_agent_text_lo = gsp_agent_text_hi = 0;
  have_libunwind = true;
  unw_backtrace_fn = trap_backtrace;
  trap_backtrace_calls = 0;

  n = here_caller(&thread, 16);
#if EXPECT_HERE_FP
  if (trap_backtrace_calls != 0 || n < 2 || !frames_reach(n, (uintptr_t)here_caller))
    fprintf(stderr, "here policy (frame pointers): libunwind calls=%u frames=%u"
            " reaches here_caller=%d\n", trap_backtrace_calls, n,
            frames_reach(n, (uintptr_t)here_caller));
  assert(trap_backtrace_calls == 0);
  assert(n >= 2 && frames_reach(n, (uintptr_t)here_caller));
  /* The depth clamp and max == 0.  */
  assert(here_caller(&thread, 1) == 1);
  assert(here_caller(&thread, 0) == 0);
  /* Unknown bounds fail closed: no speculative window above sp, at most the
     hook's own return address, and still no libunwind.  */
  n = here_caller(&unbounded, 16);
  if (n > 1 || trap_backtrace_calls != 0)
    fprintf(stderr, "here policy, unknown bounds: frames=%u libunwind calls=%u\n",
            n, trap_backtrace_calls);
  assert(n <= 1);
  n = here_caller(NULL, 16);
  if (n > 1 || trap_backtrace_calls != 0)
    fprintf(stderr, "here policy, no thread: frames=%u libunwind calls=%u\n",
            n, trap_backtrace_calls);
  assert(n <= 1);
  assert(trap_backtrace_calls == 0);
  /* The signal policy's counters are untouched by hook stacks.  */
  if (atomic_load(&allocator_fallbacks) != allocator_before
      || atomic_load(&invalid_ip_fallbacks) != invalid_before)
    fprintf(stderr, "here policy counters: allocator %llu -> %llu, invalid-IP %llu -> %llu\n",
            (unsigned long long)allocator_before, (unsigned long long)atomic_load(&allocator_fallbacks),
            (unsigned long long)invalid_before, (unsigned long long)atomic_load(&invalid_ip_fallbacks));
  assert(atomic_load(&allocator_fallbacks) == allocator_before);
  assert(atomic_load(&invalid_ip_fallbacks) == invalid_before);
  printf("hook stack counters: allocator fallbacks %llu -> %llu, invalid-IP fallbacks %llu -> %llu\n",
         (unsigned long long)allocator_before, (unsigned long long)atomic_load(&allocator_fallbacks),
         (unsigned long long)invalid_before, (unsigned long long)atomic_load(&invalid_ip_fallbacks));
  /* Leading agent frames are trimmed, then frame 0 is the call itself: make
     here_leaf's return address the "agent" and the first kept frame is the
     next caller's return address minus one.  */
  {
    uint64_t plain[GSP_MAX_FRAMES];
    unsigned m = here_caller(&thread, 16);
    assert(m >= 3);
    memcpy(plain, here_frames, sizeof(plain));
    gsp_agent_text_lo = (uintptr_t)plain[0];        /* frame 0 was ret - 1 */
    gsp_agent_text_hi = (uintptr_t)plain[0] + 2;
    unsigned trimmed = here_caller(&thread, 16);
    if (trimmed != m - 1 || here_frames[0] != plain[1] - 1)
      fprintf(stderr, "here policy, agent trim: %u -> %u frames, frame0 %#llx, next %#llx\n",
              m, trimmed, (unsigned long long)here_frames[0], (unsigned long long)plain[1]);
    assert(trimmed == m - 1 && here_frames[0] == plain[1] - 1);
    gsp_agent_text_lo = gsp_agent_text_hi = 0;
  }
  puts("PASS hook stacks walk frame pointers: libunwind never called, depth"
       " clamp, unknown bounds and no thread fail closed");
#else
  /* x86_64: a loaded libunwind is still the hook unwinder.  The trap returns
     no frames, so the frame-pointer walk fills in; the call itself is the
     point.  */
  if (trap_backtrace_calls != 1)
    fprintf(stderr, "here policy (libunwind): calls=%u\n", trap_backtrace_calls);
  assert(trap_backtrace_calls == 1);
  assert(n >= 2 && frames_reach(n, (uintptr_t)here_caller));
  assert(atomic_load(&allocator_fallbacks) == allocator_before);
  assert(atomic_load(&invalid_ip_fallbacks) == invalid_before);
  printf("hook stack counters: allocator fallbacks %llu -> %llu, invalid-IP fallbacks %llu -> %llu\n",
         (unsigned long long)allocator_before, (unsigned long long)atomic_load(&allocator_fallbacks),
         (unsigned long long)invalid_before, (unsigned long long)atomic_load(&invalid_ip_fallbacks));
  puts("PASS x86_64 hook stacks still select libunwind when it is loaded");
#endif
  have_libunwind = false;
  unw_backtrace_fn = NULL;
}

/* The chain checks the hook walk relies on, on synthetic records: a
   misaligned or out-of-bounds record, a record too close to the top to hold
   two words, a cycle and a backward link all stop the walk.  */
static void
check_chain_refusals(void)
{
  uintptr_t stack[16] __attribute__((aligned(16))) = { 0 };
  gsp_thread t = { 0 };
  uint64_t frames[8];
  uintptr_t base = (uintptr_t)stack;

  t.stack_lo = base;
  t.stack_hi = base + sizeof(stack);
  /* Two good records, then a cycle back to the second.  */
  stack[0] = base + 4 * sizeof(uintptr_t); stack[1] = 0x12345000;
  stack[4] = base + 4 * sizeof(uintptr_t); stack[5] = 0x12346000;
  assert(walk_chain(&t, base, base, frames, 0, 8) == 2);
  assert(frames[0] == 0x12345000 && frames[1] == 0x12346000);
  /* A backward link stops after its record.  */
  stack[4] = base;
  assert(walk_chain(&t, base, base, frames, 0, 8) == 2);
  /* Misaligned record.  */
  assert(walk_chain(&t, base + 4, base, frames, 0, 8) == 0);
  /* Below sp, below the stack, above it, and too close to the top.  */
  assert(walk_chain(&t, base, base + 8, frames, 0, 8) == 0);
  assert(walk_chain(&t, base - 16, base - 16, frames, 0, 8) == 0);
  assert(walk_chain(&t, base + sizeof(stack), base, frames, 0, 8) == 0);
  assert(walk_chain(&t, base + sizeof(stack) - sizeof(uintptr_t), base, frames, 0, 8) == 0);
  /* A top bound at the end of the address space must not wrap.  */
  gsp_thread top = { 0 };
  top.stack_lo = UINTPTR_MAX - 64;
  top.stack_hi = UINTPTR_MAX;
  assert(!in_stack(&top, UINTPTR_MAX - 8, UINTPTR_MAX - 64));
  /* A null return address ends the chain; max bounds it.  */
  stack[4] = base + 8 * sizeof(uintptr_t); stack[8] = 0; stack[9] = 0;
  assert(walk_chain(&t, base, base, frames, 0, 8) == 2);
  assert(walk_chain(&t, base, base, frames, 0, 1) == 1);
  puts("PASS frame-record chain: alignment, bounds, top margin, wrap, cycle, backward link, depth");
}

static __thread uintptr_t tls_marker;

int
main(void)
{
  ucontext_t uc = { 0 };
  uint64_t roots[GSP_SAVED_REG_COUNT];
#if defined(__aarch64__)
  for (unsigned i = 0; i < GSP_SAVED_REG_COUNT; i++)
    uc.uc_mcontext.regs[i] = 0x1000 + i;
  uc.uc_mcontext.pc = 0xabcdef;
  uc.uc_mcontext.sp = 0x123456;
#elif defined(__x86_64__)
  for (unsigned i = 0; i < GSP_SAVED_REG_COUNT; i++)
    uc.uc_mcontext.gregs[i] = 0x1000 + i;
  uc.uc_mcontext.gregs[REG_RIP] = 0xabcdef;
  uc.uc_mcontext.gregs[REG_RSP] = 0x123456;
#endif
  assert(GSP_CONTEXT_PC(&uc) == 0xabcdef);
  assert(GSP_CONTEXT_SP(&uc) == 0x123456);
#if defined(__aarch64__)
  assert(GSP_CONTEXT_FP(&uc) == 0x1000 + 29);
#else
  assert(GSP_CONTEXT_FP(&uc) == 0x1000 + REG_RBP);
#endif
  memcpy(roots, GSP_CONTEXT_REGS(&uc), sizeof(roots));
  for (unsigned i = 0; i < GSP_SAVED_REG_COUNT; i++)
    {
      uint64_t expected = 0x1000 + i;
#if defined(__x86_64__)
      if (i == REG_RIP) expected = 0xabcdef;
      if (i == REG_RSP) expected = 0x123456;
#endif
      assert(roots[i] == expected);
    }
  /* Initial-exec TLS must be near a nonzero architecture thread pointer. */
  uintptr_t tp = gsp_thread_pointer();
  uintptr_t marker = (uintptr_t)&tls_marker;
  assert(tp != 0 && (tp > marker ? tp - marker : marker - tp) < (1u << 20));
  init_loader_debug();
  assert(!gsp_loader_busy());
#ifdef GSP_TEST_COPY_RELOC
  /* GCC non-PIE deliberately COPY-relocates this symbol. DT_DEBUG must
     bypass it, even when its state happens to be consistent on new glibc. */
  assert(loader_debug != &_r_debug);
  printf("PASS COPY-relocated r_debug bypass: copy=%d loader=%d\n",
         (int)_r_debug.r_state, (int)loader_debug->r_state);
#endif
  struct r_debug fake = { 0 };
  struct r_debug *saved = loader_debug;
  fake.r_state = RT_ADD;
  loader_debug = &fake;
  assert(gsp_loader_busy());
  fake.r_state = RT_DELETE;
  assert(gsp_loader_busy());
  fake.r_state = RT_CONSISTENT;
  assert(!gsp_loader_busy());
  loader_debug = saved;
  struct dl_phdr_info empty = { 0 };
  struct r_debug *fallback = &_r_debug;
  assert(find_loader_debug(&empty, sizeof(empty), &fallback) == 1);
  assert(fallback == &_r_debug);
  check_frame_record(0x12345000);
  check_invalid_ip_fallback();
  check_chain_refusals();
  check_here_policy();
#if defined(__aarch64__)
  if (getauxval(AT_HWCAP) & HWCAP_PACA)
    {
      /* Linux user VA widths are <=52 bits: bit54 is an instruction PAC
         bit. Do not set the separate TBI tag or address sign bit. */
      check_frame_record(UINT64_C(0x0040000012345000));
      puts("PASS fake frame and initial LR with high instruction PAC bit");
    }
  else
    puts("SKIP synthetic PAC bits: XPACLRI is a NOP on this non-PAC CPU");
#else
  puts("n/a - ARM PAC instruction: not applicable on x86_64");
#endif
  puts("PASS native register roots, thread pointer and real frame walker");
  return 0;
}
