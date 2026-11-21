/* SPDX-License-Identifier: LGPL-2.1-or-later */
#ifndef GSP_BLOCKED_H
#define GSP_BLOCKED_H
#include <errno.h>
#include "gsp_remote_unwind.h"
GSP_HIDDEN extern atomic_int gsp_blocked_enabled;
GSP_HIDDEN extern GSP_TLS int gsp_wait_depth;
GSP_HIDDEN void gsp_blocked_init(void);
GSP_HIDDEN gsp_thread *gsp_wait_enter(const ucontext_t *, unsigned kind);
GSP_HIDDEN void gsp_wait_leave(void *);
GSP_HIDDEN void gsp_blocked_poll(gsp_thread *, unsigned state, uint64_t now);

static inline bool
gsp_wait_active(void)
{
  return atomic_load_explicit(&gsp_blocked_enabled, memory_order_relaxed)
    && !gsp_wait_depth && !gsp_in_agent && !gsp_is_internal
    && gsp_self_thread && atomic_load_explicit(&gsp_recording, memory_order_relaxed);
}

/* The capture lives in the wrapper's frame, which remains on-stack throughout
   the real call. Cleanup invalidates deferred cancellation, without changing
   the real function's result/errno. EXPR is evaluated exactly once. */
#define GSP_WAIT_CALL(KIND, EXPR)                                      \
  ({ __typeof__(EXPR) _gsp_result;                                    \
     if (!gsp_wait_active()) _gsp_result = (EXPR);                     \
     else                                                            \
       {                                                             \
         int _gsp_saved = errno, _gsp_error;                          \
         ucontext_t _gsp_context;                                     \
         gsp_thread *const _gsp_token =                               \
           gsp_remote_capture(&_gsp_context) == 0                     \
           ? gsp_wait_enter(&_gsp_context, KIND) : NULL;               \
         pthread_cleanup_push(gsp_wait_leave, _gsp_token);             \
         errno = _gsp_saved; _gsp_result = (EXPR); _gsp_error = errno;  \
         pthread_cleanup_pop(0);                                      \
         gsp_wait_leave(_gsp_token); errno = _gsp_error;               \
       }                                                             \
     _gsp_result; })
#endif
