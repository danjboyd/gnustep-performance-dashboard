#include "gsp_objc_ranges.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

static size_t linear(const gsp_objc_image_range *ranges, size_t count,
                     uintptr_t p, size_t size, size_t *hint)
{
  for (size_t k = 0; k < count; k++)
    {
      size_t i = (*hint + k) % count;
      if (p >= ranges[i].lo && p < ranges[i].hi && size <= ranges[i].hi - p)
        { *hint = i; return i; }
    }
  return SIZE_MAX;
}
int main(void)
{
  gsp_objc_image_range original[] = {
    {.lo=300, .hi=400}, {.lo=100, .hi=200}, {.lo=150, .hi=250},
    {.lo=180, .hi=190}, {.lo=400, .hi=500}, {.lo=155, .hi=160},
    {.lo=600, .hi=601}, {.lo=150, .hi=210}
  };
  size_t count = sizeof(original) / sizeof(*original);
  for (size_t i = 0; i < count; i++) original[i].ordinal = i;
  for (size_t start = 0; start < count; start++)
    {
      gsp_objc_image_range sorted[sizeof(original)/sizeof(*original)];
      memcpy(sorted, original, sizeof(sorted));
      size_t a = start, b = start, hint = 0;
      objc_sort_ranges(sorted, count, &b, &hint);
      for (size_t i = 0; i < 2600; i++)
        {
          uintptr_t p = (i * 173) % 650;
          size_t bytes = (i % 5 == 0) ? 0 : (i % 5 == 1) ? 1 : (i % 5 == 2) ? 4 : (i % 5 == 3) ? 80 : SIZE_MAX;
          size_t expected = linear(original, count, p, bytes, &a);
          size_t actual = objc_find_range(sorted, count, p, bytes, &b, &hint);
          assert((expected == SIZE_MAX) == (actual == SIZE_MAX));
          if (actual != SIZE_MAX) assert(sorted[actual].ordinal == expected);
          assert(a == b);
        }
      size_t last = objc_find_range(sorted, count, 600, 1, &b, &hint);
      assert(last != SIZE_MAX && sorted[last].ordinal == 6);
      assert(objc_find_range(sorted, count, 601, 0, &b, &hint) == SIZE_MAX);
      assert(objc_find_range(sorted, count, 270, 1, &b, &hint) == SIZE_MAX);
    }
  puts("PASS indexed image bounds agree with rotating linear lookup: overlaps, nested/adjacent ranges, misses and last bytes");
  return 0;
}
