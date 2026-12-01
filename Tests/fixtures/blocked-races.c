/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* No swallowed cancellation: cleanup re-entry ends with the thread exiting. */
#include <dlfcn.h>
#include <errno.h>
#include <poll.h>
#include <pthread.h>
#include <setjmp.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
typedef void (*read_hook)(uintptr_t);
static _Atomic(read_hook) *hook_address;
typedef void (*validate_hook)(uint32_t);
static _Atomic(validate_hook) *validate_hook_address;
static int descriptors[2], mode;
static atomic_int phase, fired, hook_done;
static uintptr_t stack_lo, stack_hi;
static pthread_t worker_thread;
static sigjmp_buf escape;
static volatile int sink;
typedef struct { uint64_t begin, end; int kind; } interval;
static interval intervals[220];
static unsigned used;
static int tid;
static void *explicit_stack;
static size_t explicit_size;
static uint64_t
stamp(void)
{
  struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
  return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}
static void
pause_ms(unsigned ms)
{
  struct timespec t = { ms / 1000, (ms % 1000) * 1000000 };
#ifdef SYS_nanosleep
  while (syscall(SYS_nanosleep, &t, &t) && errno == EINTR) { }
#else
  while (syscall(SYS_clock_nanosleep, CLOCK_MONOTONIC, 0, &t, &t)
         && errno == EINTR) { }
#endif
}
__attribute__((noinline)) int
wait_a(void)
{
  struct pollfd p = { descriptors[0], POLLIN, 0 };
  int result = poll(&p, 1, mode == 1 ? 20 : 5000);
  if (result == 1)
    {
      char byte;
      if (read(descriptors[0], &byte, 1) != 1) abort();
    }
  return result;
}
__attribute__((noinline)) int
wait_b(void)
{
  struct pollfd p = { descriptors[0], POLLIN, 0 };
  return poll(&p, 1, mode == 1 ? 20 : 180);
}
#define CHAIN(N, NEXT) __attribute__((noinline)) int N(void) \
  { int result = NEXT(); sink = result; return result; }
CHAIN(a2, wait_a) CHAIN(a1, a2) CHAIN(a0, a1)
CHAIN(b4, wait_b) CHAIN(b3, b4) CHAIN(b2, b3) CHAIN(b1, b2) CHAIN(b0, b1)
static __attribute__((noinline)) int
deep_wait(unsigned n)
{
  int result = n ? deep_wait(n - 1) : b0();
  sink = result; return result;
}
static int deep_entry(void) { return deep_wait(200); }
static void
record_wait(int kind, int (*function)(void))
{
  unsigned i = used++;
  intervals[i] = (interval){ .begin = stamp(), .kind = kind };
  atomic_store(&phase, kind);
  function();
  intervals[i].end = stamp();
}
static void
jump_handler(int signal)
{
  (void)signal; siglongjmp(escape, 1);
}
static __attribute__((noinline)) int
raw_after_jump(void)
{
  struct pollfd p = { descriptors[0], POLLIN, 0 };
#ifdef SYS_poll
  return syscall(SYS_poll, &p, 1, 180);
#else
  struct timespec timeout = { 0, 180000000 };
  return syscall(SYS_ppoll, &p, 1, &timeout, NULL, 0);
#endif
}
static void
cancel_cleanup_reentry_then_exit(void *unused)
{
  (void)unused;
  /* Do cleanup work without recursively delivering the pending cancellation. */
  pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, NULL);
  intervals[0].end = stamp();
  record_wait(2, b0);
}
static void *
worker(void *unused)
{
  (void)unused;
  tid = (int)syscall(SYS_gettid);
  pthread_attr_t attr; void *p; size_t size;
  pthread_getattr_np(pthread_self(), &attr);
  pthread_attr_getstack(&attr, &p, &size); pthread_attr_destroy(&attr);
  stack_lo = (uintptr_t)p; stack_hi = stack_lo + size;
  if (mode == 1)
    for (unsigned i = 0; i < 100; i++) record_wait(i % 2 ? 2 : 1, i % 2 ? b0 : a0);
  else if ((mode == 2 || mode == 5))
    {
      if (!sigsetjmp(escape, 1)) record_wait(1, a0);
      else intervals[0].end = stamp();
      record_wait(3, raw_after_jump);
      record_wait(2, b0);
    }
  else if (mode == 3) record_wait(1, a0);
  else if (mode == 7) record_wait(2, deep_entry);
  else if (mode == 8) record_wait(2, b0);
  else if (mode == 9) { record_wait(1, a0); record_wait(2, b0); }
  else
    {
      pthread_cleanup_push(cancel_cleanup_reentry_then_exit, NULL);
      record_wait(1, a0);
      pthread_cleanup_pop(0);
    }
  return NULL;
}
static void
interrupt_walk(uintptr_t address)
{
  if (address < stack_lo || address >= stack_hi) return;
  int expected = 0;
  if (!atomic_compare_exchange_strong(&fired, &expected, 1)) return;
  atomic_store(hook_address, NULL);
  if (mode == 5)
    {
      if (pthread_kill(worker_thread, SIGUSR1)) abort();
      while (atomic_load(&phase) != 3) pause_ms(1);
      pause_ms(2);
      atomic_store(&hook_done, 1);
      return;
    }
  if (write(descriptors[1], "x", 1) != 1) abort();
  if (mode == 3)
    {
      pthread_join(worker_thread, NULL);
      if (munmap(explicit_stack, explicit_size)) abort();
      explicit_stack = NULL;
    }
  else
    {
      /* Force wake/re-block on the different B stack during the A unwind. */
      for (unsigned i = 0; i < 500 && atomic_load(&phase) != 2; i++) pause_ms(1);
      if (atomic_load(&phase) != 2) abort();
      pause_ms(2);
    }
  atomic_store(&hook_done, 1);
}
static void
interrupt_validation(uint32_t owner)
{
  if (owner != (uint32_t)tid) return;
  atomic_store(validate_hook_address, NULL);
  interrupt_walk(stack_lo);
}

int
main(int argc, char **argv)
{
  if (argc != 2) return 2;
  mode = atoi(argv[1]);
  if (pipe(descriptors)) abort();
  hook_address = dlsym(RTLD_DEFAULT, "gsp_remote_read_hook");
  validate_hook_address = dlsym(RTLD_DEFAULT, "gsp_blocked_validate_hook");
  if (!hook_address || !validate_hook_address) return 3;
  if (mode == 9) atomic_store(validate_hook_address, interrupt_validation);
  struct sigaction action = { .sa_handler = jump_handler };
  sigemptyset(&action.sa_mask); sigaction(SIGUSR1, &action, NULL);
  if (mode == 1 || mode == 3 || mode == 5) atomic_store(hook_address, interrupt_walk);
  pthread_attr_t attr; pthread_attr_init(&attr);
  if (mode == 3)
    {
      explicit_size = 1 << 20;
      explicit_stack = mmap(NULL, explicit_size, PROT_READ | PROT_WRITE,
                            MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
      if (explicit_stack == MAP_FAILED || pthread_attr_setstack(&attr, explicit_stack, explicit_size)) abort();
    }
  if (pthread_create(&worker_thread, &attr, worker, NULL)) abort();
  pthread_attr_destroy(&attr);
  while (!atomic_load(&phase)) pause_ms(1);
  if (mode == 2 || mode == 4)
    {
      pause_ms(120); /* Permit the first wait to be cached FULL before escape. */
      if ((mode == 2 || mode == 5)) pthread_kill(worker_thread, SIGUSR1);
      else pthread_cancel(worker_thread);
    }
  if (mode == 3)
    { while (!atomic_load(&hook_done)) pause_ms(1); }
  else
    {
      void *result; pthread_join(worker_thread, &result);
      if (mode == 4 && result != PTHREAD_CANCELED) abort();
    }
  atomic_store(hook_address, NULL);
  atomic_store(validate_hook_address, NULL);
  printf("tid=%d mode=%d fired=%d\n", tid, mode, atomic_load(&fired));
  for (unsigned i = 0; i < used; i++)
    printf("interval=%d,%llu,%llu\n", intervals[i].kind,
           (unsigned long long)intervals[i].begin, (unsigned long long)intervals[i].end);
  return 0;
}
