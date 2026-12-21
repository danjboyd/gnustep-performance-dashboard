/* SPDX-License-Identifier: LGPL-2.1-or-later */
/* Hook stacks: allocations, file and network I/O from named functions, on
   the main thread and on threads that allocate the moment they start
   (before the agent may have published their stack bounds).  Built with
   frame records.  Prints its own counts for the checks to compare.

   hookstacks DIR  */
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#define ALLOCS 200
#define THREADS 4

/* Kept live until free_all, so the compiler cannot pair and drop them.  */
static void *live[2 * ALLOCS];
static int nlive;
static pthread_mutex_t live_lock = PTHREAD_MUTEX_INITIALIZER;

__attribute__((noinline)) static void
hook_alloc_site(int n)
{
  int i;

  for (i = 0; i < n; i++)
    {
      void *p = malloc(64 + i);
      pthread_mutex_lock(&live_lock);
      live[nlive++] = p;
      pthread_mutex_unlock(&live_lock);
    }
}

static void
free_all(void)
{
  while (nlive > 0)
    free(live[--nlive]);
}

__attribute__((noinline)) static void
hook_file_site(const char *dir)
{
  char path[4096], buf[4096];
  int fd;

  snprintf(path, sizeof(path), "%s/hookstacks.dat", dir);
  fd = open(path, O_CREAT | O_TRUNC | O_WRONLY, 0600);
  if (fd < 0)
    exit(2);
  memset(buf, 'h', sizeof(buf));
  if (write(fd, buf, sizeof(buf)) != (ssize_t)sizeof(buf))
    exit(2);
  close(fd);
  unlink(path);
}

__attribute__((noinline)) static void
hook_net_site(void)
{
  struct sockaddr_in a = { 0 };
  socklen_t len = sizeof(a);
  char buf[1000];
  int s, c, l;

  l = socket(AF_INET, SOCK_STREAM, 0);
  a.sin_family = AF_INET;
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  if (bind(l, (struct sockaddr *)&a, sizeof(a)) || listen(l, 1)
      || getsockname(l, (struct sockaddr *)&a, &len))
    exit(3);
  c = socket(AF_INET, SOCK_STREAM, 0);
  if (connect(c, (struct sockaddr *)&a, sizeof(a)))
    exit(3);
  s = accept(l, NULL, NULL);
  memset(buf, 'n', sizeof(buf));
  if (send(c, buf, sizeof(buf), 0) != (ssize_t)sizeof(buf))
    exit(3);
  for (size_t got = 0; got < sizeof(buf);)
    {
      ssize_t n = recv(s, buf, sizeof(buf) - got, 0);
      if (n <= 0)
        exit(3);
      got += (size_t)n;
    }
  close(s);
  close(c);
  close(l);
}

/* Allocates first thing: the agent may not have this thread's bounds yet,
   and then keeps at most one frame for these, without walking.  */
__attribute__((noinline)) static void *
hook_thread_site(void *arg)
{
  (void)arg;
  hook_alloc_site(ALLOCS / THREADS);
  return NULL;
}

int
main(int argc, char **argv)
{
  pthread_t t[THREADS];
  int i;

  if (argc != 2)
    {
      fprintf(stderr, "usage: hookstacks DIR\n");
      return 1;
    }
  hook_alloc_site(ALLOCS);
  hook_file_site(argv[1]);
  hook_net_site();
  for (i = 0; i < THREADS; i++)
    pthread_create(&t[i], NULL, hook_thread_site, NULL);
  for (i = 0; i < THREADS; i++)
    pthread_join(t[i], NULL);
  free_all();
  printf("hookstacks done: %d main allocations, %d thread allocations,"
         " 1 file write, 1000 bytes over loopback\n", ALLOCS, ALLOCS);
  return 0;
}
