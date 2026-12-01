/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Race the real wrapper leave CAS against writer-style invalidation. */
#include <assert.h>
#include <dlfcn.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
static _Atomic uint64_t *generation;
static atomic_int done;
static unsigned invalidated;
static void *
invalidate(void *unused)
{
  (void)unused;
  while (!atomic_load(&done))
    {
      uint64_t g = atomic_load(generation);
      if ((g & 1) && atomic_compare_exchange_strong(generation, &g, g + 1)) invalidated++;
    }
  return NULL;
}
static uint64_t
stamp(void)
{
  struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
  return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}
int
main(void)
{
  _Atomic uint64_t *(*get_generation)(void) = dlsym(RTLD_DEFAULT, "gsp_blocked_test_generation");
  assert(get_generation && (generation = get_generation()));
  pthread_t thread; assert(!pthread_create(&thread, NULL, invalidate, NULL));
  for (unsigned i = 0; i < 100000; i++)
    {
      assert(!(atomic_load(generation) & 1));
      assert(poll(NULL, 0, 0) == 0);
      assert(!(atomic_load(generation) & 1));
      if (!(i % 1024)) sched_yield();
    }
  uint64_t begin = stamp();
#ifdef SYS_poll
  assert(syscall(SYS_poll, NULL, 0, 180) == 0);
#else
  struct timespec timeout = { 0, 180000000 };
  assert(syscall(SYS_ppoll, NULL, 0, &timeout, NULL, 0) == 0);
#endif
  uint64_t end = stamp();
  atomic_store(&done, 1); assert(!pthread_join(thread, NULL));
  assert(invalidated > 0 && !(atomic_load(generation) & 1));
  printf("tid=%d invalidated=%u interval=3,%llu,%llu\n", (int)syscall(SYS_gettid),
         invalidated, (unsigned long long)begin, (unsigned long long)end);
  return 0;
}
