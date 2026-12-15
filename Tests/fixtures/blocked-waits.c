/* SPDX-License-Identifier: LGPL-2.1-or-later */
#include <errno.h>
#include <pthread.h>
#include <poll.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
static int kind, descriptors[2];
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cond = PTHREAD_COND_INITIALIZER;
static volatile int sink;
static atomic_int worker_tid;

static void
unlock_cleanup(void *unused)
{
  (void)unused;
  pthread_mutex_unlock(&lock);
}

__attribute__((noinline)) int
frame9(void)
{
  errno = E2BIG;
  if (kind == 1 || kind == 5)
    {
      struct pollfd p = { descriptors[0], POLLIN, 0 };
      if (kind == 1) return poll(&p, 1, 300);
#ifdef SYS_poll
      return syscall(SYS_poll, &p, 1, 300);
#else
      struct timespec timeout = { 0, 300000000 };
      return syscall(SYS_ppoll, &p, 1, &timeout, NULL, 0);
#endif
    }
  if (kind == 2)
    { struct timespec req = { 0, 300000000 }; return nanosleep(&req, NULL); }
  if (kind == 7)
    {
      int result;
      pthread_mutex_lock(&lock);
      pthread_cleanup_push(unlock_cleanup, NULL);
      result = pthread_cond_wait(&cond, &lock);
      pthread_cleanup_pop(1);
      return result;
    }
  if (kind == 3)
    {
      struct timespec deadline;
      clock_gettime(CLOCK_REALTIME, &deadline);
      deadline.tv_nsec += 300000000;
      if (deadline.tv_nsec >= 1000000000) { deadline.tv_sec++; deadline.tv_nsec -= 1000000000; }
      pthread_mutex_lock(&lock);
      int result = pthread_cond_timedwait(&cond, &lock, &deadline);
      pthread_mutex_unlock(&lock);
      return result;
    }
  int result = pthread_mutex_lock(&lock);
  pthread_mutex_unlock(&lock);
  return result;
}
#define FRAME(N, NEXT) \
  __attribute__((noinline)) int frame##N(void) \
  { int result = frame##NEXT(); sink = result; return result; }
FRAME(8, 9) FRAME(7, 8) FRAME(6, 7) FRAME(5, 6) FRAME(4, 5)
FRAME(3, 4) FRAME(2, 3) FRAME(1, 2) FRAME(0, 1)
static void *
worker(void *unused)
{
  (void)unused;
  atomic_store(&worker_tid, (int)syscall(SYS_gettid));
  int result = frame0(), error = errno;
  printf("worker_tid=%d result=%d errno=%d\n", atomic_load(&worker_tid), result, error);
  return (void *)(intptr_t)(result != (kind == 3 ? ETIMEDOUT : 0) || error != E2BIG);
}
int
main(int argc, char **argv)
{
  if (argc != 2) return 2;
  kind = atoi(argv[1]);
  if (pipe(descriptors)) abort();
  if (kind == 4) pthread_mutex_lock(&lock);
  pthread_t thread;
  if (pthread_create(&thread, NULL, worker, NULL)) abort();
  if (kind == 4)
    { struct timespec t = { 0, 350000000 }; nanosleep(&t, NULL); pthread_mutex_unlock(&lock); }
  if (kind == 7)
    {
      struct timespec delay = { 0, 100000000 };
      nanosleep(&delay, NULL);
      pthread_cancel(thread);
    }
  void *result;
  pthread_join(thread, &result);
  if (kind == 7)
    {
      int unlocked = pthread_mutex_trylock(&lock) == 0;
      if (unlocked) pthread_mutex_unlock(&lock);
      printf("worker_tid=%d canceled=%d mutex_released=%d\n",
             atomic_load(&worker_tid), result == PTHREAD_CANCELED, unlocked);
      return result == PTHREAD_CANCELED && unlocked ? 0 : 1;
    }
  return (int)(intptr_t)result;
}
