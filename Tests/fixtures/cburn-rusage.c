/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Measure the target itself, including all its threads. No interposition.
   Constructor/destructor clock boundaries exclude recorder CPU and startup
   scheduling delay. The output is a test artifact, outside the trace. */
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdlib.h>
#include <sys/resource.h>
#include <time.h>

static struct timespec begin;
static struct rusage first;
static int valid;

__attribute__((constructor)) static void
start(void)
{
  valid = clock_gettime(CLOCK_MONOTONIC, &begin) == 0
    && getrusage(RUSAGE_SELF, &first) == 0;
}

__attribute__((destructor)) static void
finish(void)
{
  struct timespec end;
  struct rusage last;
  const char *path = getenv("PD_CBURN_METRICS");
  if (!path || !valid || clock_gettime(CLOCK_MONOTONIC, &end) != 0
      || getrusage(RUSAGE_SELF, &last) != 0)
    return;
  double wall = end.tv_sec - begin.tv_sec
    + (end.tv_nsec - begin.tv_nsec) / 1e9;
  double user = last.ru_utime.tv_sec - first.ru_utime.tv_sec
    + (last.ru_utime.tv_usec - first.ru_utime.tv_usec) / 1e6;
  double system = last.ru_stime.tv_sec - first.ru_stime.tv_sec
    + (last.ru_stime.tv_usec - first.ru_stime.tv_usec) / 1e6;
  FILE *file = fopen(path, "w");
  if (file)
    {
      fprintf(file, "{\"wallSeconds\":%.9f,\"userSeconds\":%.9f,"
        "\"systemSeconds\":%.9f,\"externalCPUSeconds\":%.9f}\n",
        wall, user, system, user + system);
      fclose(file);
    }
}
