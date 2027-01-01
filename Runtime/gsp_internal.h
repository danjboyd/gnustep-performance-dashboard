/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* gsp_internal.h - private declarations of the in-process recording agent.

   The agent (libgsperf.so) is loaded into the target with LD_PRELOAD by the
   recorder, or linked directly by programs that emit signposts.  It records
   only when GSP_OUTPUT names a trace bundle in the environment at startup.

   Concurrency model
   - Every traced thread owns two single-producer rings: one written only
     from signal handlers (samples), one only from normal code (allocations,
     signposts, definitions).  A handler that interrupts normal code writes
     to the other ring, so a ring never has two producers.
   - One internal writer thread drains all rings into the event file and
     owns the file descriptor.  It also performs leak scans and finalization.
   - Signal handlers never take locks or allocate.  */

#ifndef GSP_INTERNAL_H
#define GSP_INTERNAL_H

#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <pthread.h>
#include <signal.h>
#include <time.h>
#include <ucontext.h>
#include <sys/types.h>

#include "GSPerformance/gsp_format.h"
#include "gsp_thread_states.h"
#include "gsp_arch.h"

#define GSP_EXPORT __attribute__((visibility("default")))
#define GSP_HIDDEN __attribute__((visibility("hidden")))
#define GSP_TLS __thread __attribute__((tls_model("initial-exec")))

#define GSP_MAX_THREADS 4096
#define GSP_MAX_FRAMES 128
#define GSP_RING_NORMAL (1u << 20)
#define GSP_RING_SIGNAL (256u << 10)

/* ---- configuration (read once from the environment) ---- */

typedef struct gsp_config
{
  char output[1024];          /* trace bundle directory */
  bool cpu_sampling;
  bool wall_threads_blocked;   /* opt-in cooperative blocked stacks */
  unsigned blocked_unwind_budget; /* base new walks per writer pass; cached stacks are free */
  unsigned blocked_unwind_max;    /* adaptive ceiling on new walks per pass */
  uint64_t blocked_walk_ns;       /* stop starting walks after this much walking per pass */
  bool thread_states;          /* opt-in Linux proc-state track */
  bool wall_sampling_main;    /* main-thread wall clock samples (Hangs) */
  bool allocations;
  bool refcounts;
  bool leaks;
  bool signposts;
  bool display;                /* opt-in GNUstep base display hooks */
  bool zombies;
  bool file_io;               /* File Activity */
  bool network;               /* Network */
  bool unwind_fp;             /* force frame-pointer unwinding */
  unsigned sample_interval_us;
  unsigned wall_interval_us;
  unsigned leak_interval_s;   /* 0 = only at the end of recording */
  unsigned max_frames;
  unsigned alloc_frames;
  int control_signal;
} gsp_config;

GSP_HIDDEN extern gsp_config gsp_cfg;

/* Signals used by the agent. */
#define GSP_SIG_CPU SIGPROF
#define GSP_SIG_WALL (SIGRTMIN + 3)
#define GSP_SIG_SUSPEND (SIGRTMIN + 4)
#define GSP_SIG_CONTROL_DEFAULT (SIGRTMIN + 5)

/* Control requests carried in sigqueue()'s value. */
enum { GSP_CTL_STOP = 1, GSP_CTL_LEAK_SNAPSHOT = 2, GSP_CTL_MARK = 3 };

/* ---- global state ---- */

GSP_HIDDEN extern atomic_int gsp_recording;  /* events are being collected */
GSP_HIDDEN extern atomic_int gsp_alloc_on;   /* allocation hooks record */
GSP_HIDDEN extern uintptr_t gsp_agent_text_lo, gsp_agent_text_hi;
GSP_HIDDEN extern uintptr_t gsp_writer_stack_lo, gsp_writer_stack_hi;

/* ---- rings ---- */

typedef struct gsp_ring
{
  uint8_t *buf;
  uint32_t cap;          /* power of two */
  _Atomic uint64_t head; /* producer position */
  _Atomic uint64_t tail; /* consumer position */
} gsp_ring;

/* ---- threads ---- */

enum
{
  GSP_SLOT_FREE = 0,
  GSP_SLOT_ACTIVE = 1,
  GSP_SLOT_EXITED = 2,   /* drain once more, then retire */
  GSP_SLOT_RETIRED = 3
};

typedef struct gsp_thread
{
  atomic_int state;
  gsp_state_polls state_polls; /* writer owned while ACTIVE/EXITED */
  /* Owner publishes atomics, writer alone owns the cache. Generation is
     monotonic across slot reuse, never reset to a previous incarnation. */
  _Atomic uint64_t wait_generation, wait_regs[17];
  _Atomic uintptr_t wait_wrapper_sp;
  atomic_uint wait_kind;
  uint64_t blocked_last, blocked_cache_gen, blocked_cache_epoch;
  uint32_t blocked_stack, blocked_cache_kind, blocked_cache_flags;
  pid_t tid;
  unsigned flags;              /* GSP_THREAD_* */
  char name[16];               /* last name recorded (comm, at most 15 bytes) */
  gsp_ring ring_signal;
  gsp_ring ring_normal;
  /* 0/0 until known. stack_hi is published last (release), so a reader that
     sees it nonzero also sees stack_lo. */
  uintptr_t stack_lo, stack_hi;
  bool stack_pending;          /* bounds deferred: registered in allocator context */
  uintptr_t tls_base;          /* architecture's thread pointer */
  timer_t cpu_timer;
  timer_t wall_timer;
  bool has_cpu_timer, has_wall_timer;
  volatile sig_atomic_t in_unwind;  /* normal-context libunwind in progress */
  uint64_t dropped_signal;          /* written by the owner only */
  /* stop-the-world state */
  atomic_int suspended;
  uintptr_t saved_sp;
  uintptr_t saved_tp;
  uint64_t saved_regs[GSP_SAVED_REG_COUNT];
} gsp_thread;

GSP_HIDDEN extern gsp_thread *gsp_threads[GSP_MAX_THREADS];
GSP_HIDDEN extern atomic_int gsp_thread_count;
GSP_HIDDEN extern GSP_TLS gsp_thread *gsp_self_thread;
GSP_HIDDEN extern GSP_TLS int gsp_in_agent;   /* reentrancy guard */
/* Initial-exec TLS is available before constructors and cannot allocate on
   first access from a sampling signal. Keep the whole allocator wrapper in
   scope, including its bookkeeping and every early return. */
GSP_HIDDEN extern GSP_TLS volatile sig_atomic_t gsp_allocator_depth;
static inline void
gsp_allocator_leave(int *scope)
{
  (void)scope;
  atomic_signal_fence(memory_order_seq_cst);
  gsp_allocator_depth--;
}
#define GSP_ALLOCATOR_SCOPE \
  int allocator_scope __attribute__((cleanup(gsp_allocator_leave))) = 0; \
  gsp_allocator_depth++; \
  atomic_signal_fence(memory_order_seq_cst)

GSP_HIDDEN extern GSP_TLS int gsp_is_internal;

GSP_HIDDEN gsp_thread *gsp_thread_current(void); /* registers lazily */
GSP_HIDDEN const char *gsp_sanitizer_runtime(void); /* NULL when none */
GSP_HIDDEN void gsp_alloc_resolve_sanitizer(void);
GSP_HIDDEN void gsp_thread_start_timers(gsp_thread *t);
GSP_HIDDEN void gsp_thread_finish(gsp_thread *t);

/* ---- clock ---- */

static inline uint64_t
gsp_now(void)
{
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

GSP_HIDDEN pid_t gsp_gettid(void);

/* The agent's own file I/O goes straight to the kernel: open/read/write/
   close are interposed by the File Activity hooks, and the agent must
   never re-enter itself (or call dlsym) from the writer or a handler.  */
#include <fcntl.h>
#include <sys/syscall.h>
#include <unistd.h>
static inline int gsp_sys_open(const char *path, int flags, int mode)
{ return (int)syscall(SYS_openat, AT_FDCWD, path, flags, mode); }
static inline ssize_t gsp_sys_read(int fd, void *buf, size_t n)
{ return (ssize_t)syscall(SYS_read, fd, buf, n); }
static inline ssize_t gsp_sys_write(int fd, const void *buf, size_t n)
{ return (ssize_t)syscall(SYS_write, fd, buf, n); }
static inline int gsp_sys_close(int fd)
{ return (int)syscall(SYS_close, fd); }
static inline int gsp_sys_fsync(int fd)
{ return (int)syscall(SYS_fsync, fd); }

/* ---- emitting records ----
   gsp_emit_normal may block briefly when the ring is full; gsp_emit_signal
   drops and counts instead.  Both take up to two payload pieces.  */

GSP_HIDDEN bool gsp_emit_normal(gsp_thread *t, uint16_t type, uint32_t aux,
                                uint16_t flags, uint64_t time,
                                const void *a, size_t alen,
                                const void *b, size_t blen);
GSP_HIDDEN bool gsp_emit_signal(gsp_thread *t, uint16_t type, uint32_t aux,
                                uint16_t flags, uint64_t time,
                                const void *a, size_t alen,
                                const void *b, size_t blen);

/* Writer-thread-only direct output (bypasses rings). */
GSP_HIDDEN void gsp_writer_emit(uint16_t type, uint32_t aux, uint64_t time,
                                uint32_t tid, const void *a, size_t alen,
                                const void *b, size_t blen);
GSP_HIDDEN void gsp_writer_wake(void);

/* ---- interning (normal context only) ---- */

GSP_HIDDEN uint32_t gsp_intern_string(const char *s);
GSP_HIDDEN uint32_t gsp_intern_stack(const uint64_t *frames, unsigned n);

/* ---- raw memory ---- */

GSP_HIDDEN void *gsp_map(size_t size);       /* zeroed, page aligned */
GSP_HIDDEN void *gsp_map_raw(size_t size);   /* not registered; writer only */
/* The agent's own writable segments (.data/.bss): never leak-scan roots. */
GSP_HIDDEN extern uintptr_t gsp_agent_data_ranges[4][2];
GSP_HIDDEN extern int gsp_agent_data_count;
GSP_HIDDEN void gsp_unmap(void *p, size_t size);
GSP_HIDDEN void *gsp_arena_alloc(size_t size); /* never freed */
GSP_HIDDEN bool gsp_is_agent_memory(uintptr_t lo, uintptr_t hi);
/* Copies the agent's own mmap ranges (rings, tables); returns the count. */
GSP_HIDDEN int gsp_agent_mappings(uintptr_t (*out)[2], int max);

/* ---- unwinding ---- */

GSP_HIDDEN void gsp_unwind_init(void);
/* 1 after gsp_unwind_signal when that sample used the allocator fallback. */
GSP_HIDDEN extern GSP_TLS volatile sig_atomic_t gsp_unwind_alloc_fallback;
/* Set by the sampler before gsp_unwind_signal: the signal interrupted the
   agent's own work (gsp_in_agent or gsp_is_internal was set), so a real-call
   frame recorded then is not the target's.  */
GSP_HIDDEN extern GSP_TLS volatile sig_atomic_t gsp_unwind_in_agent;
/* Set by the sampler before gsp_unwind_signal for a CPU sample.  Only CPU
   samples get the real-call and agent-work frames: wall samples (the hang
   and blocked-wait analyses) keep the interposer's own frames, as before.  */
GSP_HIDDEN extern GSP_TLS volatile sig_atomic_t gsp_unwind_cpu;
/* 1 after gsp_unwind_signal when frame 1 of that sample came from LR (AArch64). */
GSP_HIDDEN extern GSP_TLS volatile sig_atomic_t gsp_unwind_lr_frame;
GSP_HIDDEN extern GSP_TLS volatile sig_atomic_t gsp_unwind_sample_attribution;
GSP_HIDDEN unsigned gsp_unwind_signal(gsp_thread *t, void *ucontext,
                                      uint64_t *frames, unsigned max);
GSP_HIDDEN unsigned gsp_unwind_here(gsp_thread *t, uint64_t *frames,
                                    unsigned max);
GSP_HIDDEN uint32_t gsp_current_stack_id(gsp_thread *t);

/* The real function behind an interposer (v0.1.19).  While an interposer
   forwards to the function it wraps (libc's malloc, read, poll, the ObjC
   runtime's retain...), gsp_real_frame holds the address of the
   interposer's own frame record (the caller's frame pointer and return
   address).  A sample taken then is
   written as [pc, gsp_real_call + 1, caller's return address, caller's
   frames...]: readers keep it with the caller, while any other sample with
   the agent near its leaf is the agent's own work and shows as recording
   overhead.  Zero when no real call is running.  Initial-exec TLS, like
   gsp_allocator_depth, so the signal handler's reads cannot allocate.  */
GSP_HIDDEN extern GSP_TLS volatile uintptr_t gsp_real_frame;
/* Copies of the frame record's two words, for checked scopes (bit 0 of
   gsp_real_frame set): see GSP_REAL_CHECKED.  */
GSP_HIDDEN extern GSP_TLS volatile uintptr_t gsp_real_caller_fp;
GSP_HIDDEN extern GSP_TLS volatile uintptr_t gsp_real_ra;
/* Marker only: never called; its address + 1 is frame 1 of such samples.
   Exported (.dynsym), so readers still find it by name in a stripped agent,
   as the packaged one is: .symtab alone would leave them on the earlier rule. */
GSP_EXPORT void gsp_real_call(void);
/* Marker only: frame 1 of a sample taken in an allocator interposer's own
   bookkeeping (outside its real call), where the frame-pointer walk could
   skip the interposer's frame, or in a timed I/O interposer's bookkeeping
   (GSP_AGENT_WORK_SCOPE).  */
GSP_HIDDEN void gsp_agent_work(void);

/* Nonzero while a timed I/O interposer runs: its clock reads, errno save and
   restore and event recording are the agent's own work, labelled with the
   gsp_agent_work marker like the allocator's.  Its real call still carries
   gsp_real_call, which takes precedence (gsp_real_frame is set then).  It
   does not select the allocator's frame-pointer fallback.  Initial-exec TLS,
   like gsp_allocator_depth.  */
GSP_HIDDEN extern GSP_TLS volatile sig_atomic_t gsp_hook_work_depth;
static inline void
gsp_hook_work_leave(int *scope)
{
  (void)scope;
  atomic_signal_fence(memory_order_seq_cst);
  gsp_hook_work_depth--;
}
/* Use in the interposer's own body, before its bookkeeping; the scope ends
   at the end of the enclosing block, on every return.  */
#define GSP_AGENT_WORK_SCOPE \
  int agent_work_scope __attribute__((cleanup(gsp_hook_work_leave))) = 0; \
  gsp_hook_work_depth++; \
  atomic_signal_fence(memory_order_seq_cst)

typedef struct gsp_real_saved
{
  uintptr_t frame;
} gsp_real_saved;

static inline __attribute__((always_inline)) void
gsp_real_leave(gsp_real_saved *saved)
{
  atomic_signal_fence(memory_order_seq_cst);
  gsp_real_frame = saved->frame;
  atomic_signal_fence(memory_order_seq_cst);
}

typedef struct gsp_real_checked_saved
{
  uintptr_t frame, caller_fp, ra;
} gsp_real_checked_saved;

static inline __attribute__((always_inline)) void
gsp_real_checked_leave(gsp_real_checked_saved *saved)
{
  atomic_signal_fence(memory_order_seq_cst);
  gsp_real_frame = 0;
  atomic_signal_fence(memory_order_seq_cst);
  gsp_real_caller_fp = saved->caller_fp;
  gsp_real_ra = saved->ra;
  atomic_signal_fence(memory_order_seq_cst);
  gsp_real_frame = saved->frame;
  atomic_signal_fence(memory_order_seq_cst);
}

/* Use in the interposer's own body (not a helper): it records that body's
   frame.  Nested real calls (libc calling back into an interposer) save and
   restore the outer one; only the innermost counts.  A call made for the
   agent itself is told apart in the signal handler (gsp_unwind_in_agent),
   which keeps this path to one load and two stores of TLS.  The scope ends
   at the end of the enclosing block, on every return.  The agent is built
   without -fexceptions (it links only libc), so an exception unwinding
   through the scope skips its end and leaves the frame recorded: interposers
   whose real call can raise (the ObjC runtime's) use GSP_REAL_CHECKED, whose
   copies let the handler reject such a stale frame once its stack is reused.
   The frame record stays live (and is read only by this thread's signal
   handler) for the whole scope.  */
#define GSP_REAL_SCOPE_ENTER(saved) \
  do { \
    (saved).frame = gsp_real_frame; \
    atomic_signal_fence(memory_order_seq_cst); \
    gsp_real_frame = (uintptr_t)__builtin_frame_address(0); \
    atomic_signal_fence(memory_order_seq_cst); \
  } while (0)

#define GSP_REAL_CHECKED_SCOPE_ENTER(saved) \
  do { \
    uintptr_t *_gsp_rec = (uintptr_t *)__builtin_frame_address(0); \
    (saved).frame = gsp_real_frame; \
    (saved).caller_fp = gsp_real_caller_fp; \
    (saved).ra = gsp_real_ra; \
    atomic_signal_fence(memory_order_seq_cst); \
    gsp_real_frame = 0; \
    atomic_signal_fence(memory_order_seq_cst); \
    gsp_real_caller_fp = _gsp_rec[0]; \
    gsp_real_ra = _gsp_rec[1]; \
    atomic_signal_fence(memory_order_seq_cst); \
    gsp_real_frame = (uintptr_t)_gsp_rec | 1; \
    atomic_signal_fence(memory_order_seq_cst); \
  } while (0)

/* EXPR is the real call, evaluated exactly once; yields its value.  */
#define GSP_REAL(EXPR)                                                       ({ gsp_real_saved _gsp_real __attribute__((cleanup(gsp_real_leave)));         GSP_REAL_SCOPE_ENTER(_gsp_real);                                           (EXPR); })
#define GSP_REAL_VOID(EXPR)                                                  do { gsp_real_saved _gsp_real __attribute__((cleanup(gsp_real_leave)));         GSP_REAL_SCOPE_ENTER(_gsp_real);                                           (EXPR); } while (0)
#define GSP_REAL_CHECKED(EXPR) \
  ({ gsp_real_checked_saved _gsp_real __attribute__((cleanup(gsp_real_checked_leave))); \
     GSP_REAL_CHECKED_SCOPE_ENTER(_gsp_real); \
     (EXPR); })
#define GSP_REAL_CHECKED_VOID(EXPR) \
  do { gsp_real_checked_saved _gsp_real __attribute__((cleanup(gsp_real_checked_leave))); \
       GSP_REAL_CHECKED_SCOPE_ENTER(_gsp_real); \
       (EXPR); } while (0)
/* The agent's own environment lookup: scans libc's environ directly.  A
   target may export its own getenv (bash does), which after the agent's
   setenv no longer sees the inherited environment. */
GSP_HIDDEN const char *gsp_getenv(const char *name);

/* ---- subsystems ---- */

GSP_HIDDEN void gsp_sampler_init(void);
GSP_HIDDEN void gsp_sampler_stop(void);
/* Refresh only in normal context under the image-scan lock; never in a handler. */
GSP_HIDDEN void gsp_unwind_refresh_images(void);
GSP_HIDDEN void gsp_unwind_emit_stats(void);
GSP_HIDDEN void gsp_images_emit_new(gsp_thread *t);
GSP_HIDDEN void gsp_images_emit_new_writer(void);
GSP_HIDDEN bool gsp_images_changed(void);   /* writer only */
GSP_HIDDEN bool gsp_loader_busy(void);      /* async-signal-safe */
GSP_HIDDEN void gsp_alloc_init(void);
GSP_HIDDEN void gsp_alloc_tag(void *address, uint32_t class_name);
GSP_HIDDEN void gsp_alloc_stop_live(void);
GSP_HIDDEN void gsp_objc_poll(void);         /* writer: install hooks once */
GSP_HIDDEN void gsp_objc_dump_methods(void); /* writer: method table */
GSP_HIDDEN void gsp_objc_emit_stats(void);   /* writer: skipped tables */
GSP_HIDDEN void gsp_leaks_init(void);
GSP_HIDDEN void gsp_leaks_snapshot(void);    /* writer thread */
GSP_HIDDEN void gsp_signpost_init(void);
GSP_HIDDEN void gsp_display_poll(void);
GSP_HIDDEN void gsp_io_resolve(void);
GSP_HIDDEN void gsp_io_init(void);
GSP_HIDDEN void gsp_io_stop(void);

/* live block table, used by allocations and leaks */
typedef struct gsp_block
{
  uint64_t address;
  uint64_t size;
  uint32_t stack;
  uint32_t class_name;
} gsp_block;

GSP_HIDDEN void gsp_live_lock(void);
GSP_HIDDEN void gsp_live_unlock(void);
/* Calls fn for every live block; caller holds the live lock. */
GSP_HIDDEN void gsp_live_foreach(void (*fn)(const gsp_block *, void *),
                                 void *ctx);
GSP_HIDDEN uint64_t gsp_live_count(void);

/* real functions resolved with dlsym(RTLD_NEXT) */
GSP_HIDDEN extern int (*gsp_real_pthread_create)(pthread_t *,
                                                 const pthread_attr_t *,
                                                 void *(*)(void *), void *);

#include "gsp_blocked.h"

#endif
