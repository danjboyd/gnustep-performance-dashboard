/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Linked only into the test agent with --wrap=__libc_*. Deliver a sample at
   the allocator boundary while a simulated arena critical section is live.
   Recursive allocation fails immediately, rather than hanging the suite. */
#include "gsp_internal.h"
#include <unistd.h>
#include <sys/syscall.h>

static GSP_TLS int armed, sample_signal, holding, hits;

GSP_EXPORT void
controlled_allocator_arm(int operation, int sig)
{
  if (gsp_allocator_depth || holding || armed)
    _exit(90);
  armed = operation;
  sample_signal = sig;
}

GSP_EXPORT int
controlled_allocator_done(void)
{
  if (gsp_allocator_depth || holding || armed)
    _exit(91);
  return hits;
}

static void
interrupt_allocator(int operation)
{
  if (holding)
    _exit(89); /* A signal unwind attempted allocation while interrupted. */
  if (armed != operation)
    return;
  armed = 0;
  holding = 1;
  if (syscall(SYS_tgkill, getpid(), syscall(SYS_gettid), sample_signal) != 0)
    _exit(92);
  holding = 0;
  hits++;
}

#define WRAP_ALLOC(name, operation, arguments, call) \
  extern void *__real___libc_##name arguments; \
  void *__wrap___libc_##name arguments \
  { \
    interrupt_allocator(operation); \
    return __real___libc_##name call; \
  }
WRAP_ALLOC(malloc, 1, (size_t size), (size))
WRAP_ALLOC(calloc, 2, (size_t count, size_t size), (count, size))
WRAP_ALLOC(realloc, 3, (void *p, size_t size), (p, size))
WRAP_ALLOC(memalign, 4, (size_t align, size_t size), (align, size))
WRAP_ALLOC(valloc, 5, (size_t size), (size))
WRAP_ALLOC(pvalloc, 6, (size_t size), (size))
extern void __real___libc_free(void *);
void
__wrap___libc_free(void *p)
{
  interrupt_allocator(7);
  __real___libc_free(p);
}
