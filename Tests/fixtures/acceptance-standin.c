/* SPDX-License-Identifier: GPL-3.0-or-later */
/* acceptance-standin - synthetic stand-in for a Trellis profile, for
   Tests/trellis-acceptance-precheck.py.  Build with -O2 -g.

   CPU: layout_glyph_run() is always inlined into its real caller
   layout_line(), and is where the time goes, so a correct profile shows
   the inline frame *under* layout_line.  Allocations: allocate_boxes()
   mallocs at one known line (marked ALLOC-SITE) and keeps them live.  */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static volatile double sink;
static void *live[4096];

__attribute__((always_inline)) static inline double
layout_glyph_run(int n)
{
  double x = 0;
  for (int i = 0; i < n; i++)
    x += (double)(i % 13) * 0.25 + (double)(i & 7);
  return x;
}

__attribute__((noinline)) double
layout_line(int n)
{
  return layout_glyph_run(n) * 2;
}

__attribute__((noinline)) void
allocate_boxes(int count)
{
  for (int i = 0; i < count; i++)
    {
      char *box = malloc(256); /* ALLOC-SITE */
      memset(box, i, 256);
      live[i % 4096] = box;
    }
}

int
main(int argc, char **argv)
{
  int reps = argc > 1 ? atoi(argv[1]) : 4000;
  /* A varying argument keeps the compiler from computing layout_line once. */
  for (int r = 0; r < reps; r++)
    sink += layout_line(200000 + (r & 3));
  allocate_boxes(4096);
  printf("standin done %f\n", sink);
  return 0;
}
