/* cburn - CPU, allocation and leak fixture for the runtime tests.  */
#include <pthread.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>

void *keep;
static volatile double sink;

__attribute__((noinline)) double
hot_inner(int n)
{
  double x = 0;
  for (int i = 0; i < n; i++)
    x += (double)i * 0.5;
  return x;
}

__attribute__((noinline)) void
hot_outer(int reps)
{
  for (int i = 0; i < reps; i++)
    sink += hot_inner(200000);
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
  hot_outer(scaled(400));
  return arg;
}

int
main(void)
{
  pthread_t t;
  pthread_create(&t, NULL, worker, NULL);
  leak_some();
  hot_outer(scaled(800));
  pthread_join(t, NULL);
  printf("done %f\n", sink);
  return 0;
}
