/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Private interface to the opt-in display companion. It may use exception
   unwinding; the preload agent itself retains its libc-only dependency. */
#ifndef GSP_DISPLAY_API_H
#define GSP_DISPLAY_API_H
#include <stddef.h>
#include <stdint.h>
typedef struct gsp_display_api
{
  uint32_t (*intern)(const char *);
  void (*emit)(int, uint64_t, uint32_t, uint32_t, uint32_t, const char *, size_t);
  void (*diagnostic)(uint32_t, uint32_t, uint32_t, const char *);
} gsp_display_api;
#endif
