/* selector-boundary - registers selectors up to libobjc2's selector-table
   capacity boundary while the recorder's method dump is inside sel_getName.

   libobjc2 keeps selector names in a vector that starts with 65,536
   reserved slots and doubles its capacity when full; sel_getName reads its
   entry after releasing the table's lock.  With the selector-window shim
   preloaded, this fixture:
     1. fills the vector to one entry below the boundary ("at") or to the
        boundary itself ("past"), so its capacity is still 131,072;
     2. loads selector-boundary-late (a compiled class), so the recorder's
        next poll dumps a new method through sel_getName;
     3. arms the shim and waits until the writer is inside the window;
     4. registers one selector there: "at" fills the last free entry,
        "past" makes the vector reallocate under the writer.
   Then it waits for the writer to finish and exits 0.  The vector is read
   through selector_list, located with SELECTOR_LIST_OFFSET (its address
   minus sel_getName's, from libobjc's symbol table).

   From v0.1.17 the agent names compiled methods without sel_getName, so
   the window above never opens on a current agent.  "production" checks
   that: it fills the vector to the boundary, arms the shim, registers the
   reallocating 131,073rd selector, then loads the late class so the next
   poll dumps it, and waits 2.5 s.  Exit 6 if the writer entered the
   selector table's lock meanwhile.

   selector-boundary at|past|production LATE.so
   Exit 3: the dump never entered sel_getName (retry); 4: the process is
   already past the boundary; 5: the vector does not look as expected.  */
#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define BOUNDARY 131072

static void **selector_vector;

static long
vector_size (void)
{
  return ((char *) selector_vector[1] - (char *) selector_vector[0])
    / (long) sizeof (void *);
}

static long
vector_capacity (void)
{
  return ((char *) selector_vector[2] - (char *) selector_vector[0])
    / (long) sizeof (void *);
}

static int
wait_for (int *flag, int milliseconds)
{
  struct timespec pause = { 0, 1000000 };

  while (milliseconds-- > 0)
    {
      if (__atomic_load_n (flag, __ATOMIC_ACQUIRE))
        return 1;
      nanosleep (&pause, NULL);
    }
  return 0;
}

int
main (int argc, char **argv)
{
  NSAutoreleasePool *pool = [NSAutoreleasePool new];
  const char *offset = getenv ("SELECTOR_LIST_OFFSET");
  int *armed = dlsym (RTLD_DEFAULT, "gsp_test_window_armed");
  int *registered = dlsym (RTLD_DEFAULT, "gsp_test_window_registered");
  int *opened = dlsym (RTLD_DEFAULT, "gsp_test_window_open");
  int *after = dlsym (RTLD_DEFAULT, "gsp_test_window_after");
  int past;
  long target;
  long next = 0;
  char name[64];

  if (argc != 3 || offset == NULL || armed == NULL || registered == NULL
      || opened == NULL || after == NULL)
    {
      fprintf (stderr, "usage: SELECTOR_LIST_OFFSET=... selector-boundary"
               " at|past LATE.so, with the selector-window shim preloaded\n");
      return 2;
    }
  past = strcmp (argv[1], "past") == 0;
  [NSString stringWithFormat: @"%d", 1];
  selector_vector = *(void ***) ((char *) dlsym (RTLD_DEFAULT, "sel_getName")
                                 + strtol (offset, NULL, 0));
  if (vector_size () < 65536 || vector_capacity () < vector_size ())
    {
      fprintf (stderr, "selector boundary: unexpected vector (size %ld,"
               " capacity %ld)\n", vector_size (), vector_capacity ());
      return 5;
    }
  if (strcmp (argv[1], "production") == 0)
    {
      struct timespec settle = { 2, 500000000 };

      while (vector_size () < BOUNDARY)
        {
          snprintf (name, sizeof (name), "selectorBoundaryFill%ld:", next++);
          sel_registerName (name);
        }
      if (vector_size () != BOUNDARY || vector_capacity () != BOUNDARY)
        {
          fprintf (stderr, "selector boundary: at size %ld, capacity %ld\n",
                   vector_size (), vector_capacity ());
          return 4;
        }
      __atomic_store_n (armed, 1, __ATOMIC_RELEASE);
      sel_registerName ("selectorBoundaryInWindow:");
      fprintf (stderr, "selector boundary: reallocated: size %ld, capacity %ld\n",
               vector_size (), vector_capacity ());
      if (dlopen (argv[2], RTLD_NOW) == NULL)
        {
          fprintf (stderr, "selector boundary: %s\n", dlerror ());
          return 2;
        }
      nanosleep (&settle, NULL);
      if (__atomic_load_n (opened, __ATOMIC_ACQUIRE))
        {
          fprintf (stderr, "selector boundary: the dump entered sel_getName\n");
          return 6;
        }
      fprintf (stderr, "selector boundary: finished\n");
      [pool release];
      return 0;
    }
  target = past ? BOUNDARY : BOUNDARY - 1;
  fprintf (stderr, "selector boundary: %ld registered before filling\n",
           vector_size () - 65536);
  /* Fill to just short of the target, load the late class (it registers a
     few selectors of its own), then top up, so the recorder's poll has only
     microseconds to dump the late class before the shim is armed.  */
  while (vector_size () < target - 64)
    {
      snprintf (name, sizeof (name), "selectorBoundaryFill%ld:", next++);
      sel_registerName (name);
    }
  if (dlopen (argv[2], RTLD_NOW) == NULL)
    {
      fprintf (stderr, "selector boundary: %s\n", dlerror ());
      return 2;
    }
  while (vector_size () < target)
    {
      snprintf (name, sizeof (name), "selectorBoundaryFill%ld:", next++);
      sel_registerName (name);
    }
  if (vector_size () != target || vector_capacity () != BOUNDARY)
    {
      fprintf (stderr, "selector boundary: at size %ld, capacity %ld, not"
               " %ld of %d\n", vector_size (), vector_capacity (), target,
               BOUNDARY);
      return 4;
    }
  __atomic_store_n (armed, 1, __ATOMIC_RELEASE);
  /* The recorder polls once a second; the next poll dumps the late class's
     method through sel_getName, where the shim holds the writer.  */
  if (!wait_for (opened, 3000))
    {
      fprintf (stderr, "selector boundary: the dump did not enter"
               " sel_getName\n");
      return 3;
    }
  sel_registerName ("selectorBoundaryInWindow:");
  fprintf (stderr, "selector boundary: registered in the window: size %ld,"
           " capacity %ld\n", vector_size (), vector_capacity ());
  __atomic_store_n (registered, 1, __ATOMIC_RELEASE);
  /* "at": the writer returns into sel_getName and goes on with the dump.
     "past": it faults there, and the process ends before this returns.  */
  if (!wait_for (after, 2000))
    fprintf (stderr, "selector boundary: the dump did not go on\n");
  fprintf (stderr, "selector boundary: finished\n");
  [pool release];
  return 0;
}
