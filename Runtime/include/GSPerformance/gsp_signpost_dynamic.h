/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* gsp_signpost_dynamic.h - signposts without linking libgsperf (Linux).

   Not included directly: define GSP_SIGNPOST_DYNAMIC to 1 before including
   <os/signpost.h>, <os/log.h> or <GSPerformance/gsp_signpost.h>, and do not
   link -lgsperf.  The program then has no dependency on libgsperf
   (no DT_NEEDED) and runs unchanged where it is absent.

   The first signpost call, or gsp_signpost_prepare(), resolves the API once
   for the whole module (executable or shared library), in this order:

     1. libgsperf already in the process (something linked or loaded it);
     2. the recording agent preloaded by gstrace: libgsperf.so.0 from the
        agent's own directory, by full path.  It needs only libc, so no
        other library comes with it, and LD_LIBRARY_PATH is never searched;
     3. otherwise every call does nothing.

   After that a call costs one load and one branch.  Call
   gsp_signpost_prepare() at startup so the dlopen does not happen inside
   the first request, possibly while the program holds its own locks.  Set
   GSP_SIGNPOST_DEBUG=1 to print one line to stderr when step 2 fails.

   glibc 2.34 and later have dlopen in libc; on older glibc link -ldl.  */

#ifndef GSP_SIGNPOST_DYNAMIC_H
#define GSP_SIGNPOST_DYNAMIC_H

#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifdef RTLD_DEFAULT
#  define GSP_DYNAMIC_RTLD_DEFAULT RTLD_DEFAULT
#else
#  define GSP_DYNAMIC_RTLD_DEFAULT ((void *)0)   /* glibc's value, without _GNU_SOURCE */
#endif

enum { GSP_DYNAMIC_UNRESOLVED = 0, GSP_DYNAMIC_OFF = 1, GSP_DYNAMIC_ON = 2 };

/* dladdr's Dl_info, declared here so the header needs no _GNU_SOURCE. */
struct gsp_dynamic_dl_info
{
  const char *fname;
  void *fbase;
  const char *sname;
  void *saddr;
};

struct gsp_dynamic_api
{
  pthread_once_t once;
  int state;
  gsp_signpost_id_t next_id;
  gsp_log_t default_log;
  gsp_log_t (*log_create)(const char *, const char *);
  bool (*enabled)(gsp_log_t);
  bool (*is_recording)(void);
  gsp_signpost_id_t (*id_generate)(gsp_log_t);
  gsp_signpost_id_t (*id_make_with_pointer)(gsp_log_t, const void *);
  void (*emitv)(gsp_log_t, int, gsp_signpost_id_t, const char *, const char *, va_list);
  void (*log_emitv)(gsp_log_t, int, const char *, va_list);
};

/* One per module: weak, hidden definitions from every translation unit
   merge into one. */
__attribute__((weak, visibility("hidden"))) struct gsp_dynamic_api gsp_dynamic_api_ =
  { PTHREAD_ONCE_INIT, GSP_DYNAMIC_UNRESOLVED, 1, 0, 0, 0, 0, 0, 0, 0, 0 };
/* The handle every call gets when nothing was found: not NULL, so code
   that tests a log for OS_LOG_DISABLED behaves as with libgsperf. */
__attribute__((weak, visibility("hidden"))) char gsp_dynamic_off_log_;

static inline int
gsp_dynamic_bind(struct gsp_dynamic_api *api, void *handle)
{
  api->log_create = (gsp_log_t (*)(const char *, const char *))dlsym(handle, "gsp_log_create");
  api->enabled = (bool (*)(gsp_log_t))dlsym(handle, "gsp_signpost_enabled");
  api->is_recording = (bool (*)(void))dlsym(handle, "gsp_is_recording");
  api->id_generate = (gsp_signpost_id_t (*)(gsp_log_t))dlsym(handle, "gsp_signpost_id_generate");
  api->id_make_with_pointer = (gsp_signpost_id_t (*)(gsp_log_t, const void *))
    dlsym(handle, "gsp_signpost_id_make_with_pointer");
  api->emitv = (void (*)(gsp_log_t, int, gsp_signpost_id_t, const char *, const char *, va_list))
    dlsym(handle, "gsp_signpost_emitv");
  /* Absent before v0.1.14: os_log calls then do nothing. */
  api->log_emitv = (void (*)(gsp_log_t, int, const char *, va_list))dlsym(handle, "gsp_log_emitv");
  api->default_log = (gsp_log_t)dlsym(handle, "gsp_log_default_s");
  return api->log_create && api->enabled && api->is_recording && api->id_generate
    && api->id_make_with_pointer && api->emitv && api->default_log;
}

static inline void
gsp_dynamic_resolve(void)
{
  struct gsp_dynamic_api *api = &gsp_dynamic_api_;
  int on = 0;

  if (dlsym(GSP_DYNAMIC_RTLD_DEFAULT, "gsp_signpost_emitv") != NULL)
    on = gsp_dynamic_bind(api, GSP_DYNAMIC_RTLD_DEFAULT);
  else
    {
      void *agent = dlsym(GSP_DYNAMIC_RTLD_DEFAULT, "gsp_agent_signposts_enabled");
      int (*where)(const void *, struct gsp_dynamic_dl_info *) =
        (int (*)(const void *, struct gsp_dynamic_dl_info *))dlsym(GSP_DYNAMIC_RTLD_DEFAULT, "dladdr");
      struct gsp_dynamic_dl_info info;
      const char *why = NULL;
      char path[4096];

      memset(&info, 0, sizeof(info));
      if (agent == NULL)
        why = NULL;   /* not being recorded: nothing to say */
      else if (where == NULL || !where(agent, &info) || info.fname == NULL
               || strrchr(info.fname, '/') == NULL)
        why = "cannot locate the recording agent";
      else
        {
          size_t dir = (size_t)(strrchr(info.fname, '/') - info.fname);
          if (dir + sizeof("/libgsperf.so.0") > sizeof(path))
            why = "agent path too long";
          else
            {
              void *handle;
              memcpy(path, info.fname, dir);
              memcpy(path + dir, "/libgsperf.so.0", sizeof("/libgsperf.so.0"));
              handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
              if (handle == NULL)
                why = dlerror();
              else if (!(on = gsp_dynamic_bind(api, handle)))
                why = "libgsperf.so.0 lacks the signpost API";
            }
        }
      if (why != NULL)
        {
          const char *debug = getenv("GSP_SIGNPOST_DEBUG");
          if (debug != NULL && strcmp(debug, "1") == 0)
            fprintf(stderr, "gsp_signpost_dynamic: signposts off: %s\n", why);
        }
    }
  __atomic_store_n(&api->state, on ? GSP_DYNAMIC_ON : GSP_DYNAMIC_OFF, __ATOMIC_RELEASE);
}

static inline struct gsp_dynamic_api *
gsp_dynamic(void)
{
  struct gsp_dynamic_api *api = &gsp_dynamic_api_;
  int state = __atomic_load_n(&api->state, __ATOMIC_ACQUIRE);

  if (__builtin_expect(state == GSP_DYNAMIC_ON, 1))
    return api;
  if (state == GSP_DYNAMIC_UNRESOLVED)
    {
      pthread_once(&api->once, gsp_dynamic_resolve);
      if (__atomic_load_n(&api->state, __ATOMIC_ACQUIRE) == GSP_DYNAMIC_ON)
        return api;
    }
  return NULL;
}

/* Resolve now; true when signposts can reach a recording. */
static inline bool
gsp_signpost_prepare(void)
{
  return gsp_dynamic() != NULL;
}

static inline gsp_log_t
gsp_log_create(const char *subsystem, const char *category)
{
  struct gsp_dynamic_api *api = gsp_dynamic();
  return api ? api->log_create(subsystem, category) : (gsp_log_t)(void *)&gsp_dynamic_off_log_;
}

static inline gsp_log_t
gsp_dynamic_default_log(void)
{
  struct gsp_dynamic_api *api = gsp_dynamic();
  return api ? api->default_log : (gsp_log_t)(void *)&gsp_dynamic_off_log_;
}
#define GSP_LOG_DEFAULT (gsp_dynamic_default_log())

static inline bool
gsp_signpost_enabled(gsp_log_t log)
{
  struct gsp_dynamic_api *api = gsp_dynamic();
  return api ? api->enabled(log) : false;
}

static inline bool
gsp_is_recording(void)
{
  struct gsp_dynamic_api *api = gsp_dynamic();
  return api ? api->is_recording() : false;
}

static inline gsp_signpost_id_t
gsp_signpost_id_generate(gsp_log_t log)
{
  struct gsp_dynamic_api *api = gsp_dynamic();
  if (api)
    return api->id_generate(log);
  return __atomic_fetch_add(&gsp_dynamic_api_.next_id, 1, __ATOMIC_RELAXED);
}

static inline gsp_signpost_id_t
gsp_signpost_id_make_with_pointer(gsp_log_t log, const void *ptr)
{
  struct gsp_dynamic_api *api = gsp_dynamic();
  uint64_t v;
  if (api)
    return api->id_make_with_pointer(log, ptr);
  v = (uint64_t)(uintptr_t)ptr;
  return (v == 0 || v == GSP_SIGNPOST_ID_INVALID) ? GSP_SIGNPOST_ID_INVALID : v;
}

static inline void
gsp_signpost_emitv(gsp_log_t log, int kind, gsp_signpost_id_t spid,
                   const char *name, const char *format, va_list ap)
{
  struct gsp_dynamic_api *api = gsp_dynamic();
  if (api)
    api->emitv(log, kind, spid, name, format, ap);
}

static inline void gsp_signpost_emit(gsp_log_t log, int kind, gsp_signpost_id_t spid,
                                     const char *name, const char *format, ...)
  __attribute__((format(printf, 5, 6)));
static inline void
gsp_signpost_emit(gsp_log_t log, int kind, gsp_signpost_id_t spid,
                  const char *name, const char *format, ...)
{
  struct gsp_dynamic_api *api = gsp_dynamic();
  va_list ap;
  if (api == NULL)
    return;
  va_start(ap, format);
  api->emitv(log, kind, spid, name, format, ap);
  va_end(ap);
}

static inline void
gsp_log_emitv(gsp_log_t log, int level, const char *format, va_list ap)
{
  struct gsp_dynamic_api *api = gsp_dynamic();
  if (api && api->log_emitv)
    api->log_emitv(log, level, format, ap);
}

static inline void gsp_log_emit(gsp_log_t log, int level, const char *format, ...)
  __attribute__((format(printf, 3, 4)));
static inline void
gsp_log_emit(gsp_log_t log, int level, const char *format, ...)
{
  struct gsp_dynamic_api *api = gsp_dynamic();
  va_list ap;
  if (api == NULL || api->log_emitv == NULL)
    return;
  va_start(ap, format);
  api->log_emitv(log, level, format, ap);
  va_end(ap);
}

#ifdef __cplusplus
}
#endif

#endif
