/* SPDX-License-Identifier: GPL-3.0-or-later */
/* fail-trace-grow - an LD_PRELOAD library that makes the trace reader's
   array growth fail, to check that reading a trace that runs out of
   memory is reported, not a crash.  Growth to more than
   GSP_FAIL_GROW_ABOVE bytes fails (every growth when it is unset), so
   arrays that grew before still hold events when the failure comes.  */
#include <stddef.h>
#include <stdlib.h>

extern void *(*GSPTraceGrowRealloc)(void *ptr, size_t size);

static size_t limit;

static void *
fail(void *ptr, size_t size)
{
  if (size > limit)
    return NULL;
  return realloc(ptr, size);
}

__attribute__((constructor)) static void
install(void)
{
  const char *above = getenv("GSP_FAIL_GROW_ABOVE");
  limit = above ? strtoull(above, NULL, 10) : 0;
  GSPTraceGrowRealloc = fail;
}
