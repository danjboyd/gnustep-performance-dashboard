/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Writes N MiB to stderr in 4 KiB writes and prints its own write time, so
   recorder startup does not count toward the comparison. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

int
main(int argc, char **argv)
{
  size_t mib = argc > 1 ? (size_t)atoi(argv[1]) : 50;
  static char chunk[4096];
  memset(chunk, 'x', sizeof(chunk));
  chunk[sizeof(chunk) - 1] = '\n';
  struct timespec a, b;
  clock_gettime(CLOCK_MONOTONIC, &a);
  for (size_t i = 0; i < mib * 256; i++)
    for (size_t sent = 0; sent < sizeof(chunk); )
      {
        ssize_t n = write(STDERR_FILENO, chunk + sent, sizeof(chunk) - sent);
        if (n <= 0) return 3;
        sent += (size_t)n;
      }
  clock_gettime(CLOCK_MONOTONIC, &b);
  uint64_t ns = (uint64_t)(b.tv_sec - a.tv_sec) * 1000000000ull + (uint64_t)(b.tv_nsec - a.tv_nsec);
  printf("STDERR_FLOOD_NS=%llu\n", (unsigned long long)ns);
  return 0;
}
