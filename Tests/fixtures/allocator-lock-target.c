/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Deterministic allocator-lock sample.  This executable exports its own
   __libc_malloc, which the agent's malloc interposer binds to (the main
   program comes first in the global symbol scope).  It models glibc's arena
   lock with a non-recursive mutex and, for one distinctive request, sends the
   sampling signal to its own thread while holding that lock.  tgkill to the
   calling thread is delivered before it returns, so the sample always lands
   inside the allocator critical section.

   With the controlled allocating libunwind (allocating-unwinder.c), an
   unguarded signal unwinder calls _ULx86_64_init_local2, which mallocs
   through the interposer back into this function and blocks on the mutex the
   interrupted frame owns: the same shape as __lll_lock_wait_private in the
   native report.  The guarded agent walks frame pointers instead.  */
#define _GNU_SOURCE
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>
#include <sys/syscall.h>

#define TRIGGER_SIZE 31337

/* glibc's malloc alignment on x86-64 is 16, so this is malloc-equivalent and
   free-compatible; it also avoids dlsym while the allocator is in use.  */
extern void *__libc_memalign(size_t, size_t);

static pthread_mutex_t arena = PTHREAD_MUTEX_INITIALIZER;
static volatile sig_atomic_t armed_signal;
static volatile sig_atomic_t delivered;

__attribute__((visibility("default"))) void *
__libc_malloc(size_t size)
{
  void *p;

  pthread_mutex_lock(&arena);
  if (size == TRIGGER_SIZE && armed_signal)
    {
      int sig = armed_signal;
      armed_signal = 0;
      if (syscall(SYS_tgkill, (long)getpid(), (long)syscall(SYS_gettid),
                  (long)sig) != 0)
        _exit(87);
      delivered = 1;
    }
  p = __libc_memalign(16, size);
  pthread_mutex_unlock(&arena);
  return p;
}

static uint64_t
cpu_ns(void)
{
  struct timespec t;
  clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t);
  return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}

int
main(void)
{
  const char *mode = getenv("CONTROLLED_ALLOCATOR_LOCK");
  void *(*volatile allocate)(size_t) = malloc;
  void (*volatile release)(void *) = free;
  static const char message[] = "CONTROLLED_ALLOCATOR_LOCK_SAMPLE_RETURNED\n";

  if (mode == NULL)
    return 88;
  armed_signal = mode[0] == 'w' ? SIGRTMIN + 3 : SIGPROF;
  void *p = allocate(TRIGGER_SIZE);
  if (p == NULL || !delivered)
    return 89;
  syscall(SYS_write, STDERR_FILENO, message, sizeof(message) - 1);
  release(p);

  /* Ordinary work afterwards: allocation recording and sampling continue. */
  uint64_t end = cpu_ns() + 60000000ull;
  volatile uint64_t burn = 1;
  while (cpu_ns() < end)
    {
      void *q = allocate(64);
      for (unsigned i = 0; i < 10000; i++)
        burn = burn * 1664525u + 1013904223u;
      release(q);
    }
  release(allocate(12345));
  return 0;
}
