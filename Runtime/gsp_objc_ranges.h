/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Writer-only range index. Preserve the original rotating linear scan's
   selection order even when loaded segments overlap.  The index is a
   snapshot of the loader's image set, tagged with the loader's epoch: a
   dlclose after the snapshot leaves ranges for memory that may be gone, so
   callers compare epochs and read image memory only through copies that
   fail instead of faulting. */
#ifndef GSP_OBJC_RANGES_H
#define GSP_OBJC_RANGES_H
#include <link.h>          /* dl_iterate_phdr: needs _GNU_SOURCE */
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include <string.h>

typedef struct
{
  uintptr_t lo, hi, prefix_hi;
  size_t ordinal;
  bool exec, readable;
  void *image;
} gsp_objc_image_range;

/* dl_iterate_phdr's counters: every dlopen and dlclose that maps or unmaps
   an object bumps one of them, and every callback reports both. */
typedef struct { uint64_t adds, subs; } gsp_objc_loader_epoch;

static inline int
objc_read_loader_epoch(struct dl_phdr_info *info, size_t size, void *context)
{
  (void)size;
  *(gsp_objc_loader_epoch *)context
    = (gsp_objc_loader_epoch){ info->dlpi_adds, info->dlpi_subs };
  return 1;
}

/* One loader-lock round trip: the first callback carries the counters. */
static inline gsp_objc_loader_epoch
objc_loader_epoch_now(void)
{
  gsp_objc_loader_epoch epoch = { 0, 0 };
  dl_iterate_phdr(objc_read_loader_epoch, &epoch);
  return epoch;
}

static inline bool
objc_loader_epoch_equal(gsp_objc_loader_epoch a, gsp_objc_loader_epoch b)
{
  return a.adds == b.adds && a.subs == b.subs;
}

/* Appends the PT_LOAD segments of one loaded object, growing *ranges with
   map/unmap (agent memory in the agent, malloc in the tests).  False when
   storage could not grow; the caller then treats the index as incomplete. */
static inline bool
objc_append_image_ranges(const struct dl_phdr_info *info, void *image,
                         gsp_objc_image_range **ranges, size_t *used,
                         size_t *cap, void *(*map)(size_t),
                         void (*unmap)(void *, size_t))
{
  for (int i = 0; i < info->dlpi_phnum; i++)
    {
      const ElfW(Phdr) *ph = &info->dlpi_phdr[i];
      if (ph->p_type != PT_LOAD || ph->p_memsz == 0
          || ph->p_vaddr > UINTPTR_MAX - info->dlpi_addr
          || ph->p_memsz > UINTPTR_MAX - (info->dlpi_addr + ph->p_vaddr))
        continue;
      if (*used == *cap)
        {
          size_t ncap = *cap ? *cap * 2 : 256;
          gsp_objc_image_range *n = map(ncap * sizeof(*n));
          if (n == NULL)
            return false;
          if (*ranges)
            {
              memcpy(n, *ranges, *used * sizeof(*n));
              unmap(*ranges, *cap * sizeof(*n));
            }
          *ranges = n;
          *cap = ncap;
        }
      uintptr_t lo = info->dlpi_addr + ph->p_vaddr;
      size_t index = (*used)++;
      (*ranges)[index] = (gsp_objc_image_range){ .lo = lo,
        .hi = lo + ph->p_memsz, .exec = (ph->p_flags & PF_X) != 0,
        .readable = (ph->p_flags & PF_R) != 0, .image = image,
        .ordinal = index };
    }
  return true;
}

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
