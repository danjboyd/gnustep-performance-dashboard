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

   Uses libobjc2's gnustep-2.x layout (class.h, method.h).  */

#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <dlfcn.h>
#include <unistd.h>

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
