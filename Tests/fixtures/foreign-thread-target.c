/* SPDX-License-Identifier: GPL-3.0-or-later */
/* A thread created through libc's own pthread_create, bypassing the agent's
   trampoline the way another interposer (a sanitizer, an RTLD_NEXT caller)
   would. Its first allocation happens inside pthread_getattr_np, which holds
   the thread's internal lock while it reallocates. If the agent registers
   the thread there and asks pthread_getattr_np again, the thread deadlocks on
   that lock. The check runs this under Allocations with a timeout. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef int (*create_fn)(pthread_t *, const pthread_attr_t *,
                         void *(*)(void *), void *);

static void *
worker(void *arg)
{
  pthread_attr_t attr;
  void *addr = NULL;
  size_t size = 0;

  (void)arg;
  if (pthread_getattr_np(pthread_self(), &attr) != 0)
    return (void *)1;
  if (pthread_attr_getstack(&attr, &addr, &size) != 0 || size == 0)
    return (void *)2;
  pthread_attr_destroy(&attr);
  /* Ordinary work afterwards, including a non-allocator agent hook (write)
     where deferred stack bounds are filled. */
  for (int i = 0; i < 1000; i++)
    free(malloc(64 + (size_t)i));
  static const char line[] = "FOREIGN_THREAD_WORKED\n";
  if (write(STDERR_FILENO, line, sizeof(line) - 1) < 0)
    return (void *)3;
  void *keep = malloc(4096);
  memset(keep, 1, 4096);
  free(keep);
  return NULL;
}

int
main(void)
{
  void *libc = dlopen("libc.so.6", RTLD_NOW | RTLD_NOLOAD);
  create_fn create = libc ? (create_fn)dlsym(libc, "pthread_create") : NULL;
  pthread_t thread;
  void *result = (void *)-1;

  if (create == NULL)
    return 90;
  for (int round = 0; round < 4; round++)
    {
      if (create(&thread, NULL, worker, NULL) != 0)
        return 91;
      if (pthread_join(thread, &result) != 0 || result != NULL)
        return 92;
    }
  fprintf(stderr, "FOREIGN_THREADS_JOINED=4\n");
  return 0;
}
