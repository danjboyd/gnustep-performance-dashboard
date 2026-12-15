/* drift - a run that gets steadily slower, whichever side of a comparison
   it is on: the drift every interleaving order must cope with.  Synthetic.

   Each run reads a counter n from DRIFT_FILE (missing: 0), writes n + 1, and
   then spends DRIFT_BASE_MS * (1 + n * DRIFT_PERCENT / 100) milliseconds
   (default 40 ms, 1% per run), sleeping, in each of DRIFT_INTERVALS "Work"
   signpost intervals (default 3).  DRIFT_SLOWDOWN_PERCENT adds a fixed
   slowdown on top, for a real change.  Each interval spins until an absolute
   deadline, so its length is exact to microseconds whatever the load (a
   sleep can wake milliseconds late; CPU work varies with frequency).  */
#include <os/signpost.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static double
env_number(const char *name, double fallback)
{
  const char *v = getenv(name);
  return v && *v ? atof(v) : fallback;
}

int
main(void)
{
  const char *file = getenv("DRIFT_FILE");
  long n = 0;
  if (file)
    {
      FILE *f = fopen(file, "r");
      if (f) { if (fscanf(f, "%ld", &n) != 1) n = 0; fclose(f); }
      f = fopen(file, "w");
      if (!f) { perror(file); return 1; }
      fprintf(f, "%ld\n", n + 1);
      fclose(f);
    }
  double ms = env_number("DRIFT_BASE_MS", 40) * (1 + n * env_number("DRIFT_PERCENT", 1) / 100)
              * (1 + env_number("DRIFT_SLOWDOWN_PERCENT", 0) / 100);
  int intervals = (int)env_number("DRIFT_INTERVALS", 3);
  os_log_t log = os_log_create("org.gnustep.drift", OS_LOG_CATEGORY_POINTS_OF_INTEREST);
  for (int i = 0; i < intervals; i++)
    {
      os_signpost_id_t id = os_signpost_id_generate(log);
      os_signpost_interval_begin(log, id, "Work", "%ld", n);
      struct timespec now;
      clock_gettime(CLOCK_MONOTONIC, &now);
      double deadline = now.tv_sec + now.tv_nsec / 1e9 + ms / 1000;
      do
        clock_gettime(CLOCK_MONOTONIC, &now);
      while (now.tv_sec + now.tv_nsec / 1e9 < deadline);
      os_signpost_interval_end(log, id, "Work", "%ld", n);
    }
  return 0;
}
