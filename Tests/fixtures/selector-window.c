/* selector-window - preload shim for the selector-table boundary check.

   libobjc2's sel_getName looks its selector up under selector_table_lock,
   releases the lock and then reads the entry it found.  This shim widens
   that window on the recorder's writer thread ("gsp-writer") only: when the
   fixture has armed it, the writer's first release of selector_table_lock
   waits (at most two seconds) until the fixture has registered one selector,
   then returns into sel_getName.  It reports each step on stderr:
     "selector window: open"      the writer is inside sel_getName's window
     "selector window: closing"   the writer returns into sel_getName
     "selector window: the dump read past the window"
                                  the writer released the lock again, so
                                  sel_getName finished without faulting.
   SELECTOR_LOCK_OFFSET is selector_table_lock's address minus sel_getName's
   (from libobjc's symbol table).  Test use only.  */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <time.h>
#include <unistd.h>

/* Set by the fixture: arm the window; one selector registered in it.  */
int gsp_test_window_armed;
int gsp_test_window_registered;
/* Set here: the writer is in the window; it read past it.  */
int gsp_test_window_open;
int gsp_test_window_after;

static int (*real_unlock) (pthread_mutex_t *);
static void *table_lock;
static int window_state;      /* 0 idle, 1 open and closed, 2 read past */
static __thread int resolving;

static void
say (const char *text)
{
  ssize_t ignored = write (2, text, strlen (text));
  (void) ignored;
}

static int
on_writer_thread (void)
{
  char name[16] = "";

  prctl (PR_GET_NAME, name, 0, 0, 0);
  return strcmp (name, "gsp-writer") == 0;
}

__attribute__ ((constructor)) static void
selector_window_init (void)
{
  real_unlock = (int (*) (pthread_mutex_t *)) dlsym (RTLD_NEXT,
                                                      "pthread_mutex_unlock");
}

int
pthread_mutex_unlock (pthread_mutex_t *mutex)
{
  int result;

  if (real_unlock == NULL)
    selector_window_init ();
  result = real_unlock (mutex);
  if (table_lock == NULL && !resolving
      && __atomic_load_n (&gsp_test_window_armed, __ATOMIC_ACQUIRE))
    {
      const char *offset = getenv ("SELECTOR_LOCK_OFFSET");
      void *lookup;

      resolving = 1;
      lookup = dlsym (RTLD_DEFAULT, "sel_getName");
      if (lookup != NULL && offset != NULL)
        table_lock = (char *) lookup + strtol (offset, NULL, 0);
      resolving = 0;
    }
  if (table_lock == NULL || (void *) mutex != table_lock || !on_writer_thread ())
    return result;
  if (window_state == 0)
    {
      struct timespec pause = { 0, 1000000 };
      int waited;

      window_state = 1;
      say ("selector window: open\n");
      __atomic_store_n (&gsp_test_window_open, 1, __ATOMIC_RELEASE);
      for (waited = 0; waited < 2000
           && !__atomic_load_n (&gsp_test_window_registered, __ATOMIC_ACQUIRE);
           waited++)
        nanosleep (&pause, NULL);
      say ("selector window: closing\n");
    }
  else if (window_state == 1)
    {
      window_state = 2;
      say ("selector window: the dump read past the window\n");
      __atomic_store_n (&gsp_test_window_after, 1, __ATOMIC_RELEASE);
    }
  return result;
}
