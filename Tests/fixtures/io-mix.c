/* io-mix - a workload of known shape for I/O hook accounting: for the given
   number of seconds of CPU time, io_loop writes small blocks to /dev/null
   and busy spins, alternating in slices of about 1 ms each.  Built with
   frame pointers by the check that uses it.  */
#include <fcntl.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

static volatile unsigned long sink;

static double
cpu_seconds(void)
{
  struct timespec ts;
  clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts);
  return ts.tv_sec + ts.tv_nsec / 1e9;
}

__attribute__((noinline)) static void
io_loop(int fd, int n)
{
  char block[64] = { 0 };
  for (int i = 0; i < n; i++)
    if (write(fd, block, sizeof(block)) != (ssize_t)sizeof(block))
      abort();
}

__attribute__((noinline)) static void
busy(int n)
{
  for (int i = 0; i < n; i++)
    sink += (unsigned long)i * 2654435761u;
}

int
main(int argc, char **argv)
{
  double seconds = argc > 1 ? atof(argv[1]) : 1.0;
  int fd = open("/dev/null", O_WRONLY);
  if (fd < 0)
    return 1;
  double end = cpu_seconds() + seconds;
  while (cpu_seconds() < end)
    {
      io_loop(fd, 400);
      busy(400000);
    }
  close(fd);
  return 0;
}
