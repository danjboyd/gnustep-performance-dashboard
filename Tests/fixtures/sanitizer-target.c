/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Built with -fsanitize=... by Tests/sanitizer-checks.py. Exercises the
   allocation paths that mixed glibc's and the sanitizer's heaps through the
   agent's interposer (memalign family freed through free, sanitizer-
   intercepted strdup), then burns CPU so sampling still has work. */
#define _GNU_SOURCE
#include <malloc.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static uint64_t
cpu_ns(void)
{
  struct timespec t;
  clock_gettime(CLOCK_THREAD_CPUTIME_ID, &t);
  return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}

static void *
worker(void *arg)
{
  for (int i = 0; i < 2000; i++)
    {
      void *p = malloc(32 + (size_t)i % 512);
      p = realloc(p, 1024);
      free(p);
    }
  return arg;
}

__attribute__((noinline)) static void
burn(void)
{
  volatile uint64_t x = 1;
  uint64_t end = cpu_ns() + 150000000ull;
  while (cpu_ns() < end)
    for (int i = 0; i < 10000; i++)
      x = x * 1664525u + 1013904223u;
}

int
main(void)
{
  void *p;
  for (int i = 0; i < 100; i++)
    {
      p = memalign(64, 1000);
      free(p);
      p = aligned_alloc(64, 1024);
      free(p);
      if (posix_memalign(&p, 64, 2000) != 0)
        return 2;
      free(p);
      char *s = strdup("sanitizer-owned");
      s = realloc(s, 4096);
      free(s);
      p = calloc(16, 16);
      free(p);
    }
  pthread_t thread;
  if (pthread_create(&thread, NULL, worker, NULL) != 0 || pthread_join(thread, NULL) != 0)
    return 3;
  burn();
  fprintf(stderr, "SANITIZER_TARGET_DONE\n");
  return 0;
}
