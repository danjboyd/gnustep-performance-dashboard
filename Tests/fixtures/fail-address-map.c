/* SPDX-License-Identifier: GPL-3.0-or-later */
/* fail-address-map - an LD_PRELOAD library that makes the allocation
   analysis's address map allocator fail, to check that every caller of
   GSPAllocationAnalysis turns NSMallocException into a clean error.
   With GSP_FAIL_ADDRESS_MAP_WHEN set, it fails only while that file
   exists, so a GUI check can open a trace first and fail a later step.  */
#include <stddef.h>
#include <stdlib.h>
#include <unistd.h>

extern void *(*GSPAllocationAddressMapCalloc)(size_t count, size_t size);

static void *
fail(size_t count, size_t size)
{
  const char *when = getenv("GSP_FAIL_ADDRESS_MAP_WHEN");
  if (when && access(when, F_OK) != 0)
    return calloc(count, size);
  return NULL;
}

__attribute__((constructor)) static void
install(void)
{
  GSPAllocationAddressMapCalloc = fail;
}
