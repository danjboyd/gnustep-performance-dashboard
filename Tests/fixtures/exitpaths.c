/* SPDX-License-Identifier: GPL-3.0-or-later */
/* exitpaths - ways a target leaves that bypass exit():
     _exit      burn CPU, then _exit(0) (what dash and bash do)
     vfork      a vfork child fails to exec and calls _exit(127) in the
                parent's memory; the parent then burns more CPU and exits
     spawn      the same through posix_spawn of a missing file
     signal     burn CPU, then leave through _exit(0) in a SIGTERM handler
     exit3      burn CPU, then _exit(3): the status must reach the recorder
     stuck      wedge the recording agent's writer thread ("gsp-writer") in a
                signal handler that never returns, then _exit(7): the exit
                must still happen promptly, with status 7
   Each burns CPU in burn_before() and, after the child, burn_after(), so a
   profile shows whether the parent kept recording.  */
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
#include <dirent.h>
#include <sys/syscall.h>
#include <time.h>

extern char **environ;
static volatile double sink;

__attribute__((noinline)) static void burn_before(void)
{ for (int i = 0; i < 40000000; i++) sink += i * 0.5; }
__attribute__((noinline)) static void burn_after(void)
{ for (int i = 0; i < 40000000; i++) sink += i * 0.25; }
static void on_term(int sig) { (void)sig; _exit(0); }
static void wedge(int sig)
{
  (void)sig;
  struct timespec ts = { 3600, 0 };
  for (;;) nanosleep(&ts, NULL);
}

/* The tid of the thread named `name` in this process, or 0.  */
static pid_t
thread_named(const char *name)
{
  DIR *d = opendir("/proc/self/task");
  struct dirent *e;
  pid_t found = 0;
  while (d && (e = readdir(d)) != NULL && !found)
    {
      char path[300], comm[64] = "";
      snprintf(path, sizeof path, "/proc/self/task/%s/comm", e->d_name);
      FILE *f = fopen(path, "r");
      if (f && fgets(comm, sizeof comm, f) && !strncmp(comm, name, strlen(name)))
        found = (pid_t)atoi(e->d_name);
      if (f) fclose(f);
    }
  if (d) closedir(d);
  return found;
}

int
main(int argc, char **argv)
{
  const char *mode = argc > 1 ? argv[1] : "_exit";
  burn_before();
  if (!strcmp(mode, "_exit"))
    _exit(0);
  if (!strcmp(mode, "exit3"))
    _exit(3);
  if (!strcmp(mode, "stuck"))
    {
      pid_t writer = thread_named("gsp-writer");
      if (!writer)
        return 9;   /* not recorded: nothing to wedge */
      signal(SIGUSR1, wedge);
      syscall(SYS_tgkill, getpid(), writer, SIGUSR1);
      struct timespec settle = { 0, 100000000 };
      nanosleep(&settle, NULL);
      _exit(7);
    }
  if (!strcmp(mode, "signal"))
    {
      signal(SIGTERM, on_term);
      raise(SIGTERM);
      return 3;   /* not reached */
    }
  if (!strcmp(mode, "vfork"))
    {
      pid_t pid = vfork();
      if (pid == 0)
        {
          execl("/nonexistent/pd-no-such-program", "x", (char *)NULL);
          _exit(127);
        }
      int status;
      waitpid(pid, &status, 0);
      if (!WIFEXITED(status) || WEXITSTATUS(status) != 127)
        return 4;
    }
  else if (!strcmp(mode, "spawn"))
    {
      pid_t pid;
      char *args[] = { "x", NULL };
      if (posix_spawn(&pid, "/nonexistent/pd-no-such-program", NULL, NULL, args, environ) == 0)
        waitpid(pid, NULL, 0);
    }
  burn_after();
  printf("exitpaths %s done\n", mode);
  return 0;
}
