/* SPDX-License-Identifier: GPL-3.0-or-later */
/* fail-address-map - an LD_PRELOAD library that makes the allocation
   analysis's address map allocator fail, to check that every caller of
   GSPAllocationAnalysis turns NSMallocException into a clean error.  */
#include <stddef.h>

extern void *(*GSPAllocationAddressMapCalloc)(size_t count, size_t size);

static void *
fail(size_t count, size_t size)
{
  (void)count; (void)size;
  return NULL;
}

__attribute__((constructor)) static void
install(void)
{
  GSPAllocationAddressMapCalloc = fail;
}
