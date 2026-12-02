/* cburn - CPU, allocation and leak fixture for the runtime tests.  */
#include <pthread.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>

void *keep;
/* One accumulator per thread, a cache line apart.  A shared one lost an
   update now and then (two threads' sink += raced), so the printed result
   varied; now it is exact, and the slowdown checks compare it.  */
static struct { volatile double value; char pad[64 - sizeof(double)]; } sink[2];

__attribute__((noinline)) double
hot_inner(int n)
{
  double x = 0;
  for (int i = 0; i < n; i++)
    x += (double)i * 0.5;
  return x;
}

__attribute__((noinline)) void
hot_outer(int slot, int reps)
{
  for (int i = 0; i < reps; i++)
    sink[slot].value += hot_inner(200000);
}

__attribute__((noinline)) void
leak_some(void)
{
  for (int i = 0; i < 10; i++)
    {
      char *p = malloc(48);
      memset(p, 'x', 48);
      p = NULL;   /* leaked */
    }
  keep = malloc(100); /* reachable from a global */
}

/* PD_CBURN_SLOWDOWN_PERCENT=25 makes every busy loop 25% longer: the
   negative control for run-set diff gating.  Unset or 0: unchanged. */
static int
scaled(int reps)
{
  const char *s = getenv("PD_CBURN_SLOWDOWN_PERCENT");
  int p = s ? atoi(s) : 0;
  return p > 0 ? reps + reps * p / 100 : reps;
}

static void *
worker(void *arg)
{
  hot_outer(1, scaled(400));
  return arg;
}

int
main(void)
{
  pthread_t t;
  pthread_create(&t, NULL, worker, NULL);
  leak_some();
  hot_outer(0, scaled(800));
  pthread_join(t, NULL);
  printf("done %f\n", sink[0].value + sink[1].value);
  return 0;
}
