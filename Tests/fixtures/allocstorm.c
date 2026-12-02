/* allocstorm - many small allocations from a few distinct call sites, for
   exercising allocation exports at scale.  Synthetic data only.

   allocstorm [count [depths]]   (default 1200000 1)
   Three sites (make_node, make_label, make_buffer) allocate in a 3:2:1 ratio;
   every eighth allocation is kept live until exit, the rest are freed.
   With depths > 1, each allocation happens under 0..depths-1 extra
   recursive frames, giving 3 * depths distinct stacks.  */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void **kept;
static size_t nkept;

/* The barrier after malloc keeps each site's own frame (no tail call). */
#define SITE(name, expr) \
  __attribute__((noinline)) static void *name(size_t i) \
  { void *p = malloc(expr); __asm__ volatile("" : : "r"(p) : "memory"); return p; }
SITE(make_node, 48 + i % 16)
SITE(make_label, 24 + i % 8)
SITE(make_buffer, 256 + i % 64)

static volatile size_t sink;

__attribute__((noinline)) static void *
nest(size_t i, size_t depth)
{
  void *p;
  if (depth)
    p = nest(i, depth - 1);
  else
    {
      size_t pick = i % 6;
      p = pick < 3 ? make_node(i) : pick < 5 ? make_label(i) : make_buffer(i);
    }
  sink += depth;   /* not a tail call: keep one frame per level */
  return p;
}

__attribute__((noinline)) static void
storm(size_t count, size_t depths)
{
  for (size_t i = 0; i < count; i++)
    {
      void *p = nest(i, (i / 6) % depths);
      memset(p, 1, 8);
      if (i % 8 == 0) kept[nkept++] = p; else free(p);
    }
}

int
main(int argc, char **argv)
{
  size_t count = argc > 1 ? strtoul(argv[1], NULL, 10) : 1200000;
  size_t depths = argc > 2 ? strtoul(argv[2], NULL, 10) : 1;
  kept = calloc(count / 8 + 1, sizeof *kept);
  storm(count, depths ? depths : 1);
  printf("allocstorm: %zu allocations, %zu kept\n", count, nkept);
  return 0;
}
