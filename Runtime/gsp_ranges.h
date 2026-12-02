/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* gsp_ranges.h - address ranges [lo, hi) to leave out of a scan.

   gsp_ranges_normalize sorts ranges by start and merges overlapping,
   nested, adjacent and duplicate ones, so the result is disjoint with
   increasing starts and ends.  gsp_ranges_subtract relies on that to find
   its first range by binary search.  Header-only and free of agent state,
   so Tests/fixtures/range-checks.c can check it exhaustively.  */
#ifndef GSP_RANGES_H
#define GSP_RANGES_H

#include <stddef.h>
#include <stdint.h>

/* Sorts and merges in place, dropping empty ranges; returns the count. */
static inline int
gsp_ranges_normalize(uintptr_t (*r)[2], int n)
{
  int m = 0;
  for (int i = 0; i < n; i++)
    if (r[i][1] > r[i][0])
      {
        r[m][0] = r[i][0];
        r[m][1] = r[i][1];
        m++;
      }
  /* insertion sort by start: the inputs come mostly in /proc/maps order */
  for (int i = 1; i < m; i++)
    {
      uintptr_t a = r[i][0], b = r[i][1];
      int j = i - 1;
      while (j >= 0 && r[j][0] > a)
        {
          r[j + 1][0] = r[j][0];
          r[j + 1][1] = r[j][1];
          j--;
        }
      r[j + 1][0] = a;
      r[j + 1][1] = b;
    }
  int k = 0;
  for (int i = 0; i < m; i++)
    if (k && r[i][0] <= r[k - 1][1])
      {
        if (r[i][1] > r[k - 1][1])
          r[k - 1][1] = r[i][1];
      }
    else
      {
        r[k][0] = r[i][0];
        r[k][1] = r[i][1];
        k++;
      }
  return k;
}

/* Calls fn(ctx, a, b) for each piece of [lo, hi) outside the normalized
   ranges r[0..n), in address order. */
static inline void
gsp_ranges_subtract(uintptr_t (*r)[2], int n, uintptr_t lo, uintptr_t hi,
                    void (*fn)(void *, uintptr_t, uintptr_t), void *ctx)
{
  int first = 0, last = n;
  while (first < last)   /* first range that ends after lo */
    {
      int mid = first + (last - first) / 2;
      if (r[mid][1] <= lo)
        first = mid + 1;
      else
        last = mid;
    }
  for (int i = first; i < n && lo < hi; i++)
    {
      if (r[i][0] >= hi)
        break;
      if (r[i][0] > lo)
        fn(ctx, lo, r[i][0]);
      if (r[i][1] > lo)
        lo = r[i][1];
    }
  if (lo < hi)
    fn(ctx, lo, hi);
}

#endif
