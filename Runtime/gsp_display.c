/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* The optional companion carries exception-unwind support; this agent only
   depends on libc. No companion is loaded and no IMP is changed when off. */
#include "gsp_internal.h"
#include "gsp_display_api.h"
#include <dlfcn.h>
#include <string.h>
#include <stdio.h>
static atomic_int ready;
static void *companion;
static int (*install)(const gsp_display_api *);
static void (*reconcile)(void);
static bool failed;

static void
emit(int kind, uint64_t ident, uint32_t subsystem, uint32_t category,
     uint32_t name, const char *message, size_t length)
{
  if (!atomic_load(&gsp_recording) || gsp_in_agent || gsp_is_internal) return;
  gsp_in_agent++;
  gsp_thread *t = gsp_thread_current();
  if (t)
    {
      gsp_signpost_payload p = { ident, subsystem, category, name, (uint32_t)length };
      gsp_emit_normal(t, GSP_REC_SIGNPOST, kind, 0, gsp_now(),
                      &p, sizeof(p), message, length + 1);
    }
  gsp_in_agent--;
}
static void
diagnostic(uint32_t subsystem, uint32_t category, uint32_t name, const char *message)
{
  size_t length = strlen(message);
  gsp_signpost_payload p = { 0, subsystem, category, name, (uint32_t)length };
  gsp_writer_emit(GSP_REC_SIGNPOST, GSP_SIGNPOST_EVENT, gsp_now(), getpid(),
                  &p, sizeof(p), message, length + 1);
}
GSP_EXPORT int
gsp_agent_display_ready(void)
{
  return atomic_load_explicit(&ready, memory_order_acquire);
}
void
gsp_display_poll(void)
{
  if (!gsp_cfg.display || failed) return;
  /* A theme can replace a hooked IMP after install; restore it each poll. */
  if (atomic_load(&ready)) { if (reconcile) reconcile(); return; }
  if (!companion)
    {
      Dl_info info;
      char path[4096];
      if (!dladdr((void *)gsp_display_poll, &info) || !info.dli_fname) return;
      snprintf(path, sizeof(path), "%s", info.dli_fname);
      char *slash = strrchr(path, '/');
      if (!slash) return;
      snprintf(slash + 1, sizeof(path) - (size_t)(slash + 1 - path), "libgsperf-display.so");
      companion = dlopen(path, RTLD_NOW | RTLD_LOCAL | RTLD_NODELETE);
      if (companion) install = dlsym(companion, "gsp_display_install");
      if (companion) reconcile = dlsym(companion, "gsp_display_reconcile");
      if (!install)
        {
          failed = true;
          diagnostic(gsp_intern_string("gsperf.display"), gsp_intern_string("diagnostic"),
                     gsp_intern_string("hooks-unavailable"), "display companion could not be loaded");
          return;
        }
    }
  gsp_display_api callbacks = { gsp_intern_string, emit, diagnostic };
  if (install(&callbacks)) atomic_store_explicit(&ready, 1, memory_order_release);
}
