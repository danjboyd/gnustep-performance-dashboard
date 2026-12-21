/* objc-reindex LIB: the method dump's image ranges across a dlclose.
   With the agent's own epoch and segment code (gsp_objc_ranges.h): a
   dlopen and a dlclose each change the loader epoch; the snapshot taken
   while LIB was loaded still claims LIB's code (why the dump must compare
   epochs and copy, not read); the rebuilt index drops LIB's segments,
   stays sorted, and answers "not an image" for LIB's old address.  */
#include "gsp_objc_ranges.h"
#include <assert.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>

typedef struct { gsp_objc_image_range *ranges; size_t used, cap; } index_t;

static void *map_heap(size_t n) { return calloc(1, n); }
static void unmap_heap(void *p, size_t n) { (void)n; free(p); }

static int
collect(struct dl_phdr_info *info, size_t size, void *opaque)
{
  (void)size;
  index_t *x = opaque;
  return objc_append_image_ranges(info, NULL, &x->ranges, &x->used, &x->cap,
                                  map_heap, unmap_heap) ? 0 : 1;
}

static void
rebuild(index_t *x, size_t *hint, size_t *sorted_hint)
{
  x->used = 0;
  assert(dl_iterate_phdr(collect, x) == 0 && x->used > 0);
  objc_sort_ranges(x->ranges, x->used, hint, sorted_hint);
  for (size_t i = 1; i < x->used; i++)
    {
      assert(x->ranges[i - 1].lo <= x->ranges[i].lo);
      assert(x->ranges[i - 1].prefix_hi <= x->ranges[i].prefix_hi);
    }
  for (size_t i = 0; i < x->used; i++)
    assert(x->ranges[i].prefix_hi >= x->ranges[i].hi);
}

int
main(int argc, char **argv)
{
  assert(argc == 2);
  index_t x = { 0 };
  size_t hint = 0, sorted_hint = 0;

  gsp_objc_loader_epoch before = objc_loader_epoch_now();
  rebuild(&x, &hint, &sorted_hint);
  size_t without = x.used;

  void *lib = dlopen(argv[1], RTLD_NOW | RTLD_LOCAL);
  assert(lib != NULL);
  uintptr_t probe = (uintptr_t)dlsym(lib, "reindex_probe");
  assert(probe != 0);
  gsp_objc_loader_epoch loaded = objc_loader_epoch_now();
  assert(!objc_loader_epoch_equal(before, loaded) && loaded.adds > before.adds);
  rebuild(&x, &hint, &sorted_hint);
  assert(x.used > without);
  size_t found = objc_find_range(x.ranges, x.used, probe, 1, &hint, &sorted_hint);
  assert(found != SIZE_MAX && x.ranges[found].exec && objc_range_readable(&x.ranges[found]));
  puts("PASS a dlopen bumps the loader epoch and the re-index finds the new image's code");

  assert(dlclose(lib) == 0);
  gsp_objc_loader_epoch unloaded = objc_loader_epoch_now();
  assert(!objc_loader_epoch_equal(loaded, unloaded) && unloaded.subs > loaded.subs);
  /* The snapshot is unchanged: it still claims the unloaded code.  */
  assert(objc_find_range(x.ranges, x.used, probe, 1, &hint, &sorted_hint) != SIZE_MAX);
  puts("PASS a dlclose bumps the loader epoch; the old snapshot still claims the unloaded image");

  rebuild(&x, &hint, &sorted_hint);
  assert(x.used == without);
  assert(objc_find_range(x.ranges, x.used, probe, 1, &hint, &sorted_hint) == SIZE_MAX);
  assert(objc_loader_epoch_equal(unloaded, objc_loader_epoch_now()));
  puts("PASS the re-index after the dlclose drops its segments, stays sorted, and answers not an image");
  free(x.ranges);
  return 0;
}
