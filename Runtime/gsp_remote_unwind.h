/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Writer-only, fault-contained x86_64 blocked-stack unwinding. No libunwind
   headers or link dependency. Unsupported ABIs/encodings return no stack. */
#ifndef GSP_REMOTE_UNWIND_H
#define GSP_REMOTE_UNWIND_H
#include <stdint.h>
#include <stddef.h>
#include <ucontext.h>
int gsp_remote_init(void);
const char *gsp_remote_init_reason(void);
/* Initialized once by gsp_remote_init during the constructor, before wrappers
   are enabled or user worker threads start; never changed afterwards. Direct
   reads therefore need no mutable-function-pointer synchronization.
   Call directly from the wrapper: a returned capture helper frame is stale. */
extern int (*gsp_remote_capture)(ucontext_t *context);
uint64_t gsp_remote_images(void);
unsigned gsp_remote_walk(const uint64_t regs[17], uintptr_t lo, uintptr_t hi,
                         uint64_t epoch, uint64_t *frames, unsigned capacity);
/* Writer batch only: caller must validate the image epoch after all walks
   and before emitting any FULL record. */
unsigned gsp_remote_walk_in_pass(const uint64_t regs[17], uintptr_t lo, uintptr_t hi,
                                 uint64_t epoch, uint64_t *frames, unsigned capacity, unsigned *truncated);
#endif
