/* range-checks - exhaustive checks of Runtime/gsp_ranges.h, the exclusion
   ranges every leak-root scan subtracts.  For nested, overlapping,
   adjacent, duplicate and empty ranges, and random sets, in a small
   address space: no word inside an excluded range is ever scanned, every
   word outside them in [lo, hi) is scanned exactly once, and the pieces
   come in order.  Exit 0 when every check passes.  */
#include "gsp_ranges.h"
#include <stdio.h>
#include <string.h>

#define SPACE 96   /* addresses 0..SPACE-1 */

static unsigned char hits[SPACE];
static uintptr_t last_end;
static int out_of_order;

static void
record(void *ctx, uintptr_t a, uintptr_t b)
{
  (void)ctx;
  if (a < last_end || b <= a)
    out_of_order = 1;
  last_end = b;
  for (uintptr_t x = a; x < b && x < SPACE; x++)
    hits[x]++;
}

static int failures, checks;

/* Checks one range set against every [lo, hi) in the space. */
static void
check_set(const char *name, uintptr_t (*in)[2], int n)
{
  unsigned char excluded[SPACE] = { 0 };
  uintptr_t r[64][2];
  for (int i = 0; i < n; i++)
    {
      r[i][0] = in[i][0];
      r[i][1] = in[i][1];
      for (uintptr_t x = in[i][0]; x < in[i][1] && x < SPACE; x++)
        excluded[x] = 1;
    }
  int m = gsp_ranges_normalize(r, n);
  for (int i = 0; i < m; i++)
    if (r[i][1] <= r[i][0] || (i && r[i][0] <= r[i - 1][1]))
      {
        printf("FAIL %s: normalized ranges not disjoint and increasing at %d\n", name, i);
        failures++;
        return;
      }
  for (uintptr_t lo = 0; lo <= SPACE; lo++)
    for (uintptr_t hi = lo; hi <= SPACE; hi++)
      {
        memset(hits, 0, sizeof(hits));
        last_end = 0;
        out_of_order = 0;
        gsp_ranges_subtract(r, m, lo, hi, record, NULL);
        checks++;
        for (uintptr_t x = 0; x < SPACE; x++)
          {
            int want = x >= lo && x < hi && !excluded[x];
            if (hits[x] != want || out_of_order)
              {
                printf("FAIL %s: [%lu, %lu) word %lu scanned %d times (%s)\n", name,
                       (unsigned long)lo, (unsigned long)hi, (unsigned long)x, hits[x],
                       excluded[x] ? "excluded" : "not excluded");
                failures++;
                return;
              }
          }
      }
}

int
main(void)
{
  /* The review's example, scaled: B nested in A, lo inside A after B. */
  uintptr_t nested[][2] = { { 10, 90 }, { 20, 30 } };
  uintptr_t nested_rev[][2] = { { 20, 30 }, { 10, 90 } };
  uintptr_t overlap[][2] = { { 10, 40 }, { 30, 60 }, { 55, 70 } };
  uintptr_t adjacent[][2] = { { 10, 20 }, { 20, 30 }, { 30, 31 } };
  uintptr_t dup[][2] = { { 40, 50 }, { 40, 50 }, { 40, 50 } };
  uintptr_t empty[][2] = { { 30, 30 }, { 50, 40 }, { 60, 61 } };
  uintptr_t mixed[][2] = { { 70, 80 }, { 5, 15 }, { 12, 14 }, { 15, 16 }, { 70, 75 }, { 0, 1 }, { 95, 96 } };
  check_set("nested", nested, 2);
  check_set("nested, inner first", nested_rev, 2);
  check_set("overlapping", overlap, 3);
  check_set("adjacent", adjacent, 3);
  check_set("duplicate", dup, 3);
  check_set("empty and inverted", empty, 3);
  check_set("mixed", mixed, 7);
  check_set("none", NULL, 0);
  /* Random sets with many nestings and overlaps. */
  uint64_t state = 0x9E3779B97F4A7C15ull;
  for (int t = 0; t < 300 && !failures; t++)
    {
      uintptr_t r[12][2];
      int n = 1 + (int)(state % 12);
      for (int i = 0; i < n; i++)
        {
          state ^= state << 13; state ^= state >> 7; state ^= state << 17;
          uintptr_t a = (uintptr_t)(state % SPACE), len = (uintptr_t)((state >> 20) % 30);
          r[i][0] = a;
          r[i][1] = a + len > SPACE ? SPACE : a + len;
        }
      char name[32];
      snprintf(name, sizeof(name), "random set %d", t);
      check_set(name, r, n);
    }
  printf("%s: %d of %d range-subtraction cases checked\n", failures ? "FAILED" : "All passed", checks, checks);
  return failures ? 1 : 0;
}
