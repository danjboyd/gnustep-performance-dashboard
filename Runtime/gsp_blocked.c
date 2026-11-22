/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Cooperative waits and writer-side blocked wall samples. Mode off leaves
   real libc calls alone; unregistered, internal and nested calls bypass. */
#include "gsp_internal.h"
#include <dlfcn.h>
#include <poll.h>
#include <semaphore.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/select.h>
#include <sys/wait.h>
#include <unistd.h>

atomic_int gsp_blocked_enabled;
GSP_TLS int gsp_wait_depth;

static void *
resolve_wait(const char *name)
{
  int saved = errno;
  void *result = NULL;
#if defined(__x86_64__)
  if (!strcmp(name, "pthread_cond_wait") || !strcmp(name, "pthread_cond_timedwait"))
    result = dlvsym(RTLD_NEXT, name, "GLIBC_2.3.2");
#endif
  if (!result) result = dlsym(RTLD_NEXT, name);
  errno = saved;
  return result;
}

#define WAIT(NAME, TYPE, PARAMS, ARGS, KIND, ERROR_CODE)                           \
  static _Atomic(TYPE (*) PARAMS) real_##NAME;                                  \
  GSP_EXPORT TYPE NAME PARAMS                                        \
  {                                                                  \
    if (!real_##NAME) real_##NAME = resolve_wait(#NAME);           \
    if (!real_##NAME)                                                \
      { if (ERROR_CODE) return ENOSYS; errno = ENOSYS; return (TYPE)-1; } \
    if (!gsp_wait_active()) return real_##NAME ARGS;                   \
    return GSP_WAIT_CALL(KIND, real_##NAME ARGS);                      \
  }
WAIT(poll, int, (struct pollfd *fds, nfds_t n, int ms), (fds, n, ms), GSP_WAIT_POLL, false)
WAIT(ppoll, int, (struct pollfd *fds, nfds_t n, const struct timespec *t, const sigset_t *mask), (fds, n, t, mask), GSP_WAIT_POLL, false)
WAIT(select, int, (int n, fd_set *r, fd_set *w, fd_set *x, struct timeval *t), (n, r, w, x, t), GSP_WAIT_SELECT, false)
WAIT(pselect, int, (int n, fd_set *r, fd_set *w, fd_set *x, const struct timespec *t, const sigset_t *mask), (n, r, w, x, t, mask), GSP_WAIT_SELECT, false)
WAIT(epoll_wait, int, (int fd, struct epoll_event *ev, int n, int ms), (fd, ev, n, ms), GSP_WAIT_EPOLL, false)
WAIT(epoll_pwait, int, (int fd, struct epoll_event *ev, int n, int ms, const sigset_t *mask), (fd, ev, n, ms, mask), GSP_WAIT_EPOLL, false)
WAIT(nanosleep, int, (const struct timespec *req, struct timespec *rem), (req, rem), GSP_WAIT_SLEEP, false)
WAIT(clock_nanosleep, int, (clockid_t clock, int flags, const struct timespec *req, struct timespec *rem), (clock, flags, req, rem), GSP_WAIT_SLEEP, true)
WAIT(usleep, int, (useconds_t usec), (usec), GSP_WAIT_SLEEP, false)
WAIT(pthread_cond_wait, int, (pthread_cond_t *cond, pthread_mutex_t *mutex), (cond, mutex), GSP_WAIT_COND, true)
WAIT(pthread_cond_timedwait, int, (pthread_cond_t *cond, pthread_mutex_t *mutex, const struct timespec *time), (cond, mutex, time), GSP_WAIT_COND, true)
WAIT(sem_wait, int, (sem_t *sem), (sem), GSP_WAIT_SEM, false)
WAIT(sem_timedwait, int, (sem_t *sem, const struct timespec *time), (sem, time), GSP_WAIT_SEM, false)
WAIT(waitpid, pid_t, (pid_t pid, int *status, int options), (pid, status, options), GSP_WAIT_CHILD, false)

static _Atomic(int (*)(pthread_mutex_t *)) real_mutex_lock;
static _Atomic(int (*)(pthread_mutex_t *)) real_mutex_trylock;
GSP_EXPORT int
pthread_mutex_lock(pthread_mutex_t *mutex)
{
  if (!real_mutex_lock) real_mutex_lock = resolve_wait("pthread_mutex_lock");
  if (!real_mutex_lock) return ENOSYS;
  if (!gsp_wait_active()) return real_mutex_lock(mutex);
  int saved = errno;
  int result = real_mutex_trylock(mutex);
  errno = saved;
  if (result != EBUSY) return result;
  return GSP_WAIT_CALL(GSP_WAIT_MUTEX, real_mutex_lock(mutex));
}

void
gsp_blocked_init(void)
{
#define RESOLVE(NAME) real_##NAME = resolve_wait(#NAME)
  RESOLVE(poll); RESOLVE(ppoll); RESOLVE(select); RESOLVE(pselect);
  RESOLVE(epoll_wait); RESOLVE(epoll_pwait); RESOLVE(nanosleep);
  RESOLVE(clock_nanosleep); RESOLVE(usleep); RESOLVE(pthread_cond_wait);
  RESOLVE(pthread_cond_timedwait); RESOLVE(sem_wait); RESOLVE(sem_timedwait); RESOLVE(waitpid);
#undef RESOLVE
  real_mutex_lock = resolve_wait("pthread_mutex_lock");
  real_mutex_trylock = resolve_wait("pthread_mutex_trylock");
  if (!gsp_cfg.wall_threads_blocked) return;
  int error = gsp_cfg.unwind_fp ? ENOTSUP : gsp_remote_init();
  if (!real_mutex_trylock || !real_mutex_lock) error = ENOSYS;
  if (!error) atomic_store(&gsp_blocked_enabled, 1);
  else
    {
      char message[192];
      snprintf(message, sizeof(message),
               "Blocked full stacks unavailable [%s]: errno %d (%s); retaining partial syscall leaves.",
               gsp_cfg.unwind_fp ? "forced-fp" : !real_mutex_trylock || !real_mutex_lock ? "wait-api" : gsp_remote_init_reason(),
               error, strerror(error));
      gsp_writer_emit(GSP_REC_DIAGNOSTIC, GSP_DIAGNOSTIC_BLOCKED_STACKS_UNAVAILABLE,
                      gsp_now(), 0, message, strlen(message) + 1, NULL, 0);
    }
}

gsp_thread *
gsp_wait_enter(const ucontext_t *ctx, unsigned kind)
{
#if defined(__x86_64__)
  static const int map[17] = { REG_RAX, REG_RDX, REG_RCX, REG_RBX, REG_RSI,
    REG_RDI, REG_RBP, REG_RSP, REG_R8, REG_R9, REG_R10, REG_R11, REG_R12,
    REG_R13, REG_R14, REG_R15, REG_RIP };
  gsp_thread *t = gsp_self_thread;
  gsp_wait_depth = 1;
  for (unsigned i = 0; i < 17; i++)
    atomic_store_explicit(&t->wait_regs[i], i == 10 || i == 11 ? 0
                          : ctx->uc_mcontext.gregs[map[i]], memory_order_relaxed);
  atomic_store_explicit(&t->wait_kind, kind, memory_order_relaxed);
  /* Odd means a complete, published wait context; even means unavailable. */
  atomic_fetch_add_explicit(&t->wait_generation, 1, memory_order_seq_cst);
  return t;
#else
  (void)ctx; (void)kind; return NULL;
#endif
}

void
gsp_wait_leave(void *token)
{
  gsp_thread *t = token;
  if (!t) return;
  if (atomic_load_explicit(&t->wait_generation, memory_order_relaxed) & 1)
    atomic_fetch_add_explicit(&t->wait_generation, 1, memory_order_seq_cst);
  gsp_wait_depth = 0;
}

static uint32_t
partial_stack(gsp_thread *t, int32_t *syscall_nr)
{
  char path[80], data[512];
  snprintf(path, sizeof(path), "/proc/self/task/%d/syscall", t->tid);
  int fd = gsp_sys_open(path, O_RDONLY | O_CLOEXEC, 0);
  if (fd < 0) return 0;
  ssize_t size = gsp_sys_read(fd, data, sizeof(data) - 1);
  gsp_sys_close(fd);
  if (size <= 0) return 0;
  data[size] = 0;
  long nr; unsigned long args[6], sp, pc;
  if (sscanf(data, "%ld %lx %lx %lx %lx %lx %lx %lx %lx", &nr,
             &args[0], &args[1], &args[2], &args[3], &args[4], &args[5], &sp, &pc) != 9)
    {
      if (sscanf(data, "%ld %lx %lx", &nr, &sp, &pc) != 3 || nr != -1) return 0;
    }
  *syscall_nr = nr >= 0 && nr <= INT32_MAX ? (int32_t)nr : -1;
  uint64_t frame = pc;
  return pc ? gsp_intern_stack(&frame, 1) : 0;
}

void
gsp_blocked_poll(gsp_thread *t, unsigned state, uint64_t now)
{
  uint64_t elapsed = t->blocked_last ? now - t->blocked_last : 10000000;
  t->blocked_last = now;
  if (state != 'S' && state != 'D') return;
  if (elapsed > 40000000) elapsed = 40000000;
  if (!elapsed) return;
  uint64_t gen = atomic_load_explicit(&t->wait_generation, memory_order_acquire);
  uint64_t epoch = gsp_loader_busy() ? 0 : gsp_remote_images();
  if (!(gen & 1) || gen != t->blocked_cache_gen || epoch != t->blocked_cache_epoch)
    t->blocked_stack = 0;
  unsigned kind = t->blocked_stack ? t->blocked_cache_kind
    : atomic_load_explicit(&t->wait_kind, memory_order_relaxed);
  bool full = false;
  if ((gen & 1) && epoch)
    {
      if (!t->blocked_stack)
        {
          uint64_t regs[17], frames[GSP_MAX_FRAMES];
          for (unsigned i = 0; i < 17; i++)
            regs[i] = atomic_load_explicit(&t->wait_regs[i], memory_order_relaxed);
          atomic_thread_fence(memory_order_acquire);
          if (gen == atomic_load_explicit(&t->wait_generation, memory_order_acquire))
            {
              unsigned count = gsp_remote_walk(regs, t->stack_lo, t->stack_hi,
                                                epoch, frames, GSP_MAX_FRAMES);
              if (count) t->blocked_stack = gsp_intern_stack(frames, count);
            }
        }
      atomic_thread_fence(memory_order_acquire);
      full = t->blocked_stack && gen == atomic_load_explicit(&t->wait_generation, memory_order_acquire)
        && atomic_load_explicit(&t->state, memory_order_acquire) == GSP_SLOT_ACTIVE
        && !gsp_loader_busy() && epoch == gsp_remote_images();
      if (full)
        { t->blocked_cache_gen = gen; t->blocked_cache_epoch = epoch; t->blocked_cache_kind = kind; }
      else t->blocked_stack = 0;
    }
  gsp_blocked_payload payload = { elapsed, t->blocked_stack,
    full ? GSP_BLOCKED_FULL : GSP_BLOCKED_PARTIAL, full ? kind : GSP_WAIT_UNKNOWN, -1 };
  if (!full) payload.stack = partial_stack(t, &payload.syscall_nr);
  if (atomic_load_explicit(&t->state, memory_order_acquire) != GSP_SLOT_ACTIVE) return;
  gsp_writer_emit(GSP_REC_BLOCKED_SAMPLE, 0, now, t->tid, &payload, sizeof(payload), NULL, 0);
}
