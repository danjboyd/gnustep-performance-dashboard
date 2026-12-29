/* overhead-mix - a workload of known cost for overhead accounting.
   Synthetic data only.

   overhead-mix [seconds [mallocs]]   (default 3 64)
   Each round runs three fixed busy loops in a 5:3:2 ratio (busy_a, busy_b,
   busy_c) and then alloc_loop, which makes `mallocs` small allocations and
   frees them.  The busy loops never allocate, so with Allocations on any
   change in their share of the application's CPU is attribution error.  */
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

#define UNIT 20000UL

static volatile unsigned long sink;

__attribute__((noinline)) static void
spin(unsigned long n)
{
  unsigned long x = sink;
  for (unsigned long i = 0; i < n; i++)
    x = x * 6364136223846793005UL + 1442695040888963407UL;
  sink = x;
}

__attribute__((noinline)) static void busy_a(void) { spin(5 * UNIT); __asm__ volatile("" ::: "memory"); }
__attribute__((noinline)) static void busy_b(void) { spin(3 * UNIT); __asm__ volatile("" ::: "memory"); }
__attribute__((noinline)) static void busy_c(void) { spin(2 * UNIT); __asm__ volatile("" ::: "memory"); }

__attribute__((noinline)) static void
alloc_loop(unsigned long n)
{
  void *p[64];
  for (unsigned long i = 0; i < n; i++)
    {
      p[i % 64] = malloc(32 + i % 64);
      __asm__ volatile("" : : "r"(p[i % 64]) : "memory");
      if (i % 64 == 63)
        for (int j = 0; j < 64; j++)
          free(p[j]);
    }
  for (unsigned long j = 0; j < n % 64; j++)
    free(p[j]);
}

static double
now(void)
{
  struct timespec t;
  clock_gettime(CLOCK_MONOTONIC, &t);
  return t.tv_sec + t.tv_nsec / 1e9;
}

int
main(int argc, char **argv)
{
  double seconds = argc > 1 ? atof(argv[1]) : 3.0;
  unsigned long mallocs = argc > 2 ? strtoul(argv[2], NULL, 10) : 64;
  double end = now() + seconds;
  unsigned long rounds = 0;
  while (now() < end)
    {
      busy_a();
      busy_b();
      busy_c();
      alloc_loop(mallocs);
      rounds++;
    }
  printf("rounds %lu mallocs %lu\n", rounds, rounds * mallocs);
  return 0;
}
