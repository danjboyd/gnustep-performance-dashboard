/* Illustration for a local issue review, NOT a proposed runtime change.
   Compile with Clang ARC, blocks, -O2 and -fobjc-runtime=gnustep-2.2.
   Link only libobjc and the tested checkout's own Test/Test.m root support
   (that support file is compiled without ARC). No Foundation or PD library.
   GCC is expected to reject the block/ARC constructs; record that refusal. */
#define _GNU_SOURCE 1
#import "Test.h"
#include <stdio.h>
#include <dlfcn.h>

extern void *_Block_copy(const void *block);
extern void _Block_release(const void *block);

static unsigned freed[6], called[6];
static const char *names[] = { "copy-release", "escaping-no-copy", "noescape",
  "frame-exit-copy-release", "frame-exit-escaping-no-copy", "frame-exit-noescape" };

@interface Capture : Test
{
  unsigned slot;
}
- (void) setSlot: (unsigned)value;
- (void) touch;
@end
@implementation Capture
- (void) setSlot: (unsigned)value { slot = value; }
- (void) touch { called[slot]++; }
- (void) dealloc { freed[slot]++; }
@end

@interface Consumer : Test
- (void) copyAndCall: (void (^)(void))callback;
- (void) callEscaping: (void (^)(void))callback;
- (void) callNonescaping: (__attribute__((noescape)) void (^)(void))callback;
@end
@implementation Consumer
- (void) copyAndCall: (void (^)(void))callback
{
  void *copy = _Block_copy((__bridge const void *)callback);
  printf("CALL case=copy-release input=%p copy=%p\n", (__bridge void *)callback, copy);
  if (copy)
    {
      ((__bridge void (^)(void))copy)();
      _Block_release(copy);
    }
}
- (void) callEscaping: (void (^)(void))callback
{
  printf("CALL case=escaping-no-copy input=%p\n", (__bridge void *)callback);
  callback();
}
- (void) callNonescaping: (__attribute__((noescape)) void (^)(void))callback
{
  printf("CALL case=noescape input=%p\n", (__bridge void *)callback);
  callback();
}
@end

static void
provider(const char *symbol, const void *address)
{
  Dl_info info;
  if (dladdr(address, &info) && info.dli_fname)
    printf("PROVIDER symbol=%s path=%s\n", symbol, info.dli_fname);
  else
    printf("PROVIDER symbol=%s path=UNKNOWN\n", symbol);
}

static __attribute__((noinline)) int
perform_case(unsigned index)
{
  void *pool = objc_autoreleasePoolPush();
  {
    Capture *capture = [Capture new];
    [capture setSlot: index];
    Consumer *consumer = [Consumer new];
    void *inner = objc_autoreleasePoolPush();
    switch (index % 3)
      {
      case 0:
        {
          [consumer copyAndCall: ^{ [capture touch]; }];
          break;
        }
      case 1:
        {
          [consumer callEscaping: ^{ [capture touch]; }];
          break;
        }
      case 2:
        {
          [consumer callNonescaping: ^{ [capture touch]; }];
          break;
        }
      }
    objc_autoreleasePoolPop(inner);
    consumer = nil;
    capture = nil;
  }
  objc_autoreleasePoolPop(pool);
  if (index < 3)
    printf("RESULT case=%s called=%u deallocated=%u phase=after-pools\n",
      names[index], called[index], freed[index]);
  return called[index] == 1;
}

int
main(void)
{
  unsigned index;
  int valid = 1;
#ifdef __clang__
  printf("COMPILER clang=%s root=upstream-Test Foundation_linked=0\n", __clang_version__);
#else
  printf("COMPILER non-clang root=upstream-Test Foundation_linked=0\n");
#endif
  provider("objc_getClass", (const void *)&objc_getClass);
  provider("_Block_copy", (const void *)&_Block_copy);
  provider("_Block_release", (const void *)&_Block_release);
  for (index = 0; index < 6; index++)
    {
      void *pool = objc_autoreleasePoolPush();
      valid &= perform_case(index);
      objc_autoreleasePoolPop(pool);
      if (index >= 3)
        printf("RESULT case=%s called=%u deallocated=%u phase=after-frame-and-pool\n",
          names[index], called[index], freed[index]);
      valid &= freed[index] <= 1;
      if (index % 3 == 2) valid &= freed[index] == 1;
    }
  printf("DIAGNOSTIC valid_controls=%d escaping_lifetime_pass_assertions=0\n", valid);
  return valid ? 0 : 1;
}
