/* SPDX-License-Identifier: GPL-3.0-or-later */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <malloc.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define REQUIRE(test) do { if (!(test)) return __LINE__; } while (0)

int
main(void)
{
  void (*arm)(int, int) = dlsym(RTLD_DEFAULT, "controlled_allocator_arm");
  int (*done)(void) = dlsym(RTLD_DEFAULT, "controlled_allocator_done");
  void *library = dlopen("libunwind.so.8", RTLD_NOW | RTLD_NOLOAD);
  unsigned (*cursors)(void) = library ? dlsym(library, "controlled_signal_cursors") : NULL;
  REQUIRE(arm && done && cursors);
  int sig = getenv("CONTROLLED_WALL") ? SIGRTMIN + 3 : SIGPROF;
  int hits = 0;
  for (int entry = 0; entry < 10; entry++)
    {
      void *p = NULL;
      /* realloc/free need an existing block before arming the boundary. */
      if (entry == 2 || entry == 3 || entry == 9)
        p = malloc(64);
      int operation[] = { 1, 2, 3, 3, 4, 4, 4, 5, 6, 7 };
      arm(operation[entry], sig);
      switch (entry)
        {
        case 0: p = malloc(23456); break;
        case 1: p = calloc(2, 11728); break;
        case 2: p = realloc(p, 23456); break;
        case 3: p = reallocarray(p, 2, 11728); break;
        case 4: p = memalign(64, 23488); break;
        case 5: p = aligned_alloc(64, 23488); break;
        case 6: REQUIRE(posix_memalign(&p, 64, 23488) == 0); break;
        case 7: p = valloc(23456); break;
        case 8: p = pvalloc(23456); break;
        case 9: free(p); p = NULL; break;
        }
      REQUIRE(entry == 9 || p != NULL);
      REQUIRE(done() == ++hits);
      free(p);
      /* A sample outside allocator scope must still enter libunwind. */
      unsigned before = cursors();
      REQUIRE(raise(sig) == 0);
      REQUIRE(cursors() > before);
    }
  /* Early returns and nested delegations must restore the depth too. */
  void *p = NULL;
  REQUIRE(posix_memalign(&p, 3, 64) == EINVAL);
  volatile size_t huge = SIZE_MAX;
  REQUIRE(reallocarray(NULL, huge, 2) == NULL && errno == ENOMEM);
  p = realloc(NULL, 64);
  REQUIRE(p != NULL);
  REQUIRE(realloc(p, 0) == NULL);
  REQUIRE(done() == hits);
  fprintf(stderr, "CONTROLLED_ALLOCATOR_SAMPLES=%d\n", hits);
  if (getenv("CONTROLLED_LIVE"))
    {
      /* Leaks: samples while the live-block lock is held from the objc tag
         hook and from the leak scan's lock section. */
      void (*live_arm)(int) = dlsym(RTLD_DEFAULT, "controlled_live_arm");
      void (*live_tag)(void *) = dlsym(RTLD_DEFAULT, "controlled_live_tag");
      void (*live_scan)(void) = dlsym(RTLD_DEFAULT, "controlled_live_scan_section");
      int (*live_done)(void) = dlsym(RTLD_DEFAULT, "controlled_live_done");
      REQUIRE(live_arm && live_tag && live_scan && live_done);
      p = malloc(48);
      REQUIRE(p != NULL);
      live_arm(sig);
      live_tag(p);
      REQUIRE(live_done() == 1);
      fprintf(stderr, "CONTROLLED_LIVE_TAG_SAMPLED\n");
      live_arm(sig);
      live_scan();
      REQUIRE(live_done() == 2);
      free(p);
      fprintf(stderr, "CONTROLLED_LIVE_SAMPLES=%d\n", live_done());
    }
  return 0;
}
