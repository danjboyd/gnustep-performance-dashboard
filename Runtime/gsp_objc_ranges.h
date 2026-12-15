/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Writer-only range index. Preserve the original rotating linear scan's
   selection order even when loaded segments overlap. */
#ifndef GSP_OBJC_RANGES_H
#define GSP_OBJC_RANGES_H
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

typedef struct
{
  uintptr_t lo, hi, prefix_hi;
  size_t ordinal;
  bool exec, readable;
  void *image;
} gsp_objc_image_range;

static bool
objc_range_contains(const gsp_objc_image_range *range, uintptr_t p, size_t size)
{
  return p >= range->lo && p < range->hi && size <= range->hi - p;
}

static bool
objc_range_readable(const gsp_objc_image_range *range)
{
  return range != NULL && range->readable;
}

static void
objc_sort_ranges(gsp_objc_image_range *ranges, size_t count,
                 size_t *hint, size_t *sorted_hint)
{
  /* Image sets are small. Insertion sort needs neither malloc nor scratch
     storage, and runs once per dump rather than once per lookup. */
  for (size_t i = 1; i < count; i++)
    {
      gsp_objc_image_range value = ranges[i];
      size_t j = i;
      while (j && ranges[j - 1].lo > value.lo)
        { ranges[j] = ranges[j - 1]; j--; }
      ranges[j] = value;
    }
  if (!count) { *sorted_hint = 0; return; }
  *hint %= count;
  uintptr_t maximum = 0;
  for (size_t i = 0; i < count; i++)
    {
      if (ranges[i].hi > maximum) maximum = ranges[i].hi;
      ranges[i].prefix_hi = maximum;
      if (ranges[i].ordinal == *hint) *sorted_hint = i;
    }
}

static size_t
objc_find_range(const gsp_objc_image_range *ranges, size_t count,
                uintptr_t p, size_t size, size_t *hint, size_t *sorted_hint)
{
  if (!count) return SIZE_MAX;
  if (*sorted_hint < count && ranges[*sorted_hint].ordinal == *hint
      && objc_range_contains(&ranges[*sorted_hint], p, size))
    return *sorted_hint;
  size_t lo = 0, hi = count;
  while (lo < hi)
    {
      size_t mid = lo + (hi - lo) / 2;
      if (ranges[mid].lo <= p) lo = mid + 1;
      else hi = mid;
    }
  size_t best = SIZE_MAX, distance = count;
  /* Prefix maxima retain enclosing ranges when a later, nested range is
     too short. Choose the first match in the original cyclic order, not
     whichever overlapping range binary search happened to encounter. */
  while (lo && ranges[lo - 1].prefix_hi > p)
    {
      size_t i = --lo;
      if (!objc_range_contains(&ranges[i], p, size)) continue;
      size_t delta = ranges[i].ordinal >= *hint ? ranges[i].ordinal - *hint
        : count - *hint + ranges[i].ordinal;
      if (delta < distance) { best = i; distance = delta; }
    }
  if (best != SIZE_MAX)
    { *hint = ranges[best].ordinal; *sorted_hint = best; }
  return best;
}
#endif
