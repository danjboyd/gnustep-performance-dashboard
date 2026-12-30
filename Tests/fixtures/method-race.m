/* method-race.m - the state the agent's method dump must survive.

   libobjc2's class_addMethod links a malloc'd method list into a class
   before it fills the list in.  This fixture builds that state on purpose,
   prepending a list with stale words to a class the compiler emitted, then
   registers a class so the recorder's once-a-second dump runs while the
   list is in place.  The list stays until exit, so the final dump meets it
   too.

     method-race stale     count 1, size 24, but the method's IMP and
                           selector are stale pointers (what the writer
                           read when httpish crashed)
     method-race badnext   the list's next pointer is stale and unmapped
     method-race unload LIB
                           LIB (method-unload.so) is loaded, and unloaded
                           from inside the dump: this file's
                           process_vm_readv, which the agent's writer calls
                           by name for every read of class metadata,
                           dlcloses LIB when the writer first reads from
                           LIB, so the agent goes on holding LIB's ranges
                           and a pointer into it.  Deterministic: no sleep
                           decides when.  (Up to v0.1.16 this hook was
                           sel_getName, which the dump no longer calls.)

   Uses libobjc2's gnustep-2.x layout (class.h, method.h).  */

#define _GNU_SOURCE 1   /* dl_iterate_phdr, process_vm_readv */
#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>
#include <unistd.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <limits.h>
#include <sys/uio.h>
#include <link.h>

struct fixture_method { void *imp; void *selector; const char *types; };
struct fixture_list
{
  struct fixture_list *next;
  int count;
  size_t size;
  struct fixture_method methods[1];
};

/* A stale "selector": its first word is a small index, an empty slot in
   libobjc2's selector table, so sel_getName dereferences NULL.  */
static uintptr_t stale_words[2] = { 8, 0 };
static void phantom_method(void) { }
/* Relocated read-only data that looks like a method list, but is not one. */
static const struct fixture_list image_garbage = {
  NULL, 1, sizeof(struct fixture_method),
  {{ (void *)phantom_method, stale_words, "v16@0:8" }}
};

/* unload mode */
static void *unload_handle;
static const char *unload_path;
static uintptr_t unload_lo, unload_hi;
static atomic_int unload_armed, unload_ready, unload_done;
static pthread_t main_thread;

/* LIB's mapped span, from /proc/self/maps; false when nothing is mapped. */
static bool
mapped_span(const char *path, uintptr_t *lo, uintptr_t *hi)
{
  FILE *maps = fopen("/proc/self/maps", "r");
  char line[4096];
  bool found = false;
  if (maps == NULL)
    return false;
  while (fgets(line, sizeof(line), maps))
    {
      unsigned long a, b;
      char *name = strchr(line, '/');
      if (name == NULL || sscanf(line, "%lx-%lx", &a, &b) != 2)
        continue;
      name[strcspn(name, "\n")] = 0;
      if (strcmp(name, path) != 0)
        continue;
      if (!found || a < *lo) *lo = a;
      if (!found || b > *hi) *hi = b;
      found = true;
    }
  fclose(maps);
  return found;
}

/* The agent also reads (build-ID notes) from inside dl_iterate_phdr's
   callback, where a dlclose would free the link map being iterated.  The
   unload waits for a read made outside it: the dump's.  */
static __thread int iterating;

int
dl_iterate_phdr(int (*callback)(struct dl_phdr_info *, size_t, void *), void *data)
{
  static int (*real)(int (*)(struct dl_phdr_info *, size_t, void *), void *);
  if (real == NULL)
    real = (int (*)(int (*)(struct dl_phdr_info *, size_t, void *), void *))
      dlsym(RTLD_NEXT, "dl_iterate_phdr");
  iterating++;
  int result = real(callback, data);
  iterating--;
  return result;
}

ssize_t
process_vm_readv(pid_t pid, const struct iovec *local, unsigned long liovcnt,
                 const struct iovec *remote, unsigned long riovcnt, unsigned long flags)
{
  static ssize_t (*real)(pid_t, const struct iovec *, unsigned long,
                         const struct iovec *, unsigned long, unsigned long);
  if (real == NULL)
    real = (ssize_t (*)(pid_t, const struct iovec *, unsigned long,
                        const struct iovec *, unsigned long, unsigned long))
      dlsym(RTLD_NEXT, "process_vm_readv");
  if (riovcnt == 1 && !iterating && atomic_load(&unload_armed)
      && !pthread_equal(pthread_self(), main_thread))
    {
      /* Armed before the dlopen, so a dump that starts before main has
         LIB's span waits for it here instead of reading LIB unseen.  */
      for (int i = 0; i < 2000 && !atomic_load(&unload_ready); i++)
        usleep(1000);
      uintptr_t p = (uintptr_t)remote[0].iov_base;
      if (atomic_load(&unload_ready) && p >= unload_lo && p < unload_hi
          && atomic_exchange(&unload_armed, 0))
        {
          uintptr_t lo, hi;
          int closed = dlclose(unload_handle);
          atomic_store(&unload_done,
                       closed == 0 && !mapped_span(unload_path, &lo, &hi) ? 1 : 2);
        }
    }
  return real(pid, local, liovcnt, remote, riovcnt, flags);
}

@interface RaceTarget : NSObject
- (double) spin: (int)n;
@end

@implementation RaceTarget
- (double) spin: (int)n
{
  volatile double x = 0;
  for (int i = 0; i < n; i++)
    x += i * 0.5;
  return x;
}
@end

int
main(int argc, char **argv)
{
  @autoreleasepool
    {
      const char *mode = argc > 1 ? argv[1] : "stale";
      BOOL unavailable = strcmp(mode, "unavailable") == 0;
      main_thread = pthread_self();
      if (strcmp(mode, "unload") == 0)
        {
          char resolved[PATH_MAX];
          if (argc < 3 || realpath(argv[2], resolved) == NULL)
            { fprintf(stderr, "unload library not found\n"); return 1; }
          unload_path = strdup(resolved);
          atomic_store(&unload_armed, 1);
          if ((unload_handle = dlopen(resolved, RTLD_NOW | RTLD_LOCAL)) == NULL
              || !mapped_span(resolved, &unload_lo, &unload_hi))
            { fprintf(stderr, "unload library load failed: %s\n", dlerror()); return 1; }
          atomic_store(&unload_ready, 1);
          /* The class count changed, so the next poll dumps; wait for it to
             reach the library's names.  */
          for (int i = 0; i < 100 && atomic_load(&unload_done) == 0; i++)
            [NSThread sleepForTimeInterval: 0.05];
          int done = atomic_load(&unload_done);
          printf("unloaded during the dump: %s\n",
                 done == 1 ? "yes" : done == 2 ? "closed but still mapped" : "no");
          [NSThread sleepForTimeInterval: 1.5];
          printf("method-race %s done\n", mode);
          return 0;
        }
      if (unavailable)
        [NSThread sleepForTimeInterval: 1.2];
      if ((strcmp(mode, "category") == 0 || unavailable)
          && (argc < 3 || dlopen(argv[2], RTLD_NOW | RTLD_GLOBAL) == NULL))
        { fprintf(stderr, "category load failed: %s\n", dlerror()); return 1; }
      /* The test caller supplies a disposable copy for this mode. The image
         stays loaded, but its ELF metadata cannot be opened by the writer. */
      if (unavailable && unlink(argv[2]) != 0)
        { perror("unlink fixture image"); return 1; }
      RaceTarget *t = [RaceTarget new];
      Class cls = [RaceTarget class];
      struct fixture_list **head
        = (struct fixture_list **)((char *)(__bridge void *)cls + 0x38);
      struct fixture_list *list = malloc(sizeof(*list));

      /* Build the dispatch table first, so the stale entry is never
         called.  */
      [t spin: 1];
      list->next = *head;
      list->count = 1;
      list->size = sizeof(struct fixture_method);
      list->methods[0].imp = stale_words;
      list->methods[0].selector = stale_words;
      list->methods[0].types = "v16@0:8";
      if (strcmp(mode, "badnext") == 0)
        list->next = (struct fixture_list *)(uintptr_t)0x10;
      if (strcmp(mode, "imagenext") == 0)
        {
          list->next = (struct fixture_list *)&image_garbage;
          printf("phantom IMP %p\n", (void *)phantom_method);
        }
      __atomic_store_n(head, list, __ATOMIC_RELEASE);

      /* A new class changes the class count, so the poll dumps.  */
      Class extra = objc_allocateClassPair([NSObject class], "RaceExtra", 0);
      objc_registerClassPair(extra);
      [NSThread sleepForTimeInterval: 2.5];
      printf("spin %.0f\n", [t spin: 30000000]);
      printf("method-race %s done\n", mode);
    }
  return 0;
}
